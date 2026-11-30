package dev.syncr.prototype.link

import dev.syncr.core.LinkMessage
import dev.syncr.core.LinkOffer
import dev.syncr.core.LinkRole
import dev.syncr.core.LinkWatch
import dev.syncr.core.PadPath
import dev.syncr.core.PadToolMessage
import dev.syncr.core.WatchAction
import dev.syncr.core.WatchPass
import dev.syncr.core.linkOffer
import dev.syncr.core.negotiate

/**
 * Everything the link tells the app, as one stream (deepen-link-v2 R.4): the session emits the first group, [LinkClient] acts on the
 * second and passes the rest on, and the app's one callback gets what is left. Called on the link thread.
 */
sealed interface LinkEvent {
    // From the session; the client calms [Status] (see its StatusGate) before the app sees it.
    data class Status(val status: SessionStatus) : LinkEvent
    data class Target(val target: StreamTarget) : LinkEvent
    data class Pointer(val status: PointerStatus) : LinkEvent
    /** The Mac's `welcome` settled whether both sides carry the tool bar's messages (`tools`). */
    data class Tools(val on: Boolean) : LinkEvent
    /** The Mac changed the tool state (tablet-tools-v1 W.1): adopt it, do not send it back. */
    data class Tool(val tool: PadToolMessage) : LinkEvent
    /** Where the Mac put the text lines and cards of the sheet it shows (native pad v1 N.3). */
    data class Layout(val layout: LinkMessage.Layout) : LinkEvent

    // For the client alone: it acts on these and does not pass them on.
    /** The session is over on the Mac's say-so or ours. [fatal]: reconnecting cannot help until the user acts. */
    data class Close(val reason: String, val fatal: Boolean) : LinkEvent
    /** The Mac also takes preview frames as datagrams on [port], each starting with [key]. */
    data class Datagrams(val port: Int, val key: Long) : LinkEvent
    /** The Mac also takes preview frames by Bluetooth LE: it advertises [service] for this connection; payloads start with [key]. */
    data class Bluetooth(val service: String, val key: Long) : LinkEvent
    /** One line for the link's log. */
    data class Log(val line: String) : LinkEvent
    /** The trackpad queue fell behind and pointer mode ended: it stays off, past a reconnect, until the app asks again. */
    data object PointerExpired : LinkEvent

    // Made by the client for the app.
    /** A session reached `welcome` on [endpoint]. */
    data class Connected(val endpoint: Endpoint) : LinkEvent
    /** The Mac asked for these notes (`want`). */
    data class Wanted(val ids: List<String>) : LinkEvent
    /** The Mac confirmed a note with `have`. */
    data class Delivered(val id: String, val seq: Long) : LinkEvent
}

/** What the pad asks of the Mac with `padmode`. */
data class PadWish(val local: Boolean, val aspect: Double, val read: Boolean = false)

/**
 * The client side of one connection, as a state machine (wifi-link-v0 §3). Link thread only; it never touches a socket:
 * it queues control messages on the [SendScheduler] and reacts to what [onControl] is given.
 *
 * hello, then either `welcome` (token accepted) or `pair`, a four-digit [submitCode], `paired` and `welcome`. After
 * welcome: the manifest, ping every 2 s, `viewing` and `pad` as the app sets them.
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
    /** The link version this phone speaks: sent in `hello`, and the most it will act on. 0 behaves exactly as wifi-link-v0. */
    private val version: Int = Messages.VERSION,
    /** The core's dead-link watch for this connection (deepen-link P.2): when to ping and when to give up. The client's watchdog drives it. */
    val watch: LinkWatch = LinkWatch(LinkRole.PHONE, clock.nowMs().toULong()),
) : PointerGate {
    init { scheduler.pointerGate = this }

    @Volatile var phase = Phase.CONNECTING
        private set

    private var viewing: String? = null
    private var padOn = false
    private var peerVersion = 0
    private var pointerWanted = false
    private var pointerStatus = PointerStatus()
    private var pointerSeq = 0L
    /** The Mac reads the phone-clock stamp on pointer packets (it said `ptime` in welcome). */
    private var stampsPointer = false
    private var padWish: PadWish? = null
    /** Both sides said `tools` (tablet-tools-v1): the tool state and the pad's paths and history may be sent. */
    private var toolsOn = false
    /** The newest tool state we hold (n and ack not used here) and the one the Mac last held (sent by us or received), so a state is never sent back. */
    private var toolWish: PadToolMessage? = null
    private var toolPeer: PadToolMessage? = null
    private var toolSent = 0L
    private var toolTaken = -1L
    /** The pen frame the Mac last reported while the pad was open: asked for again after a reconnect, so the pad resumes where it was. */
    private var padFrame: CanvasRect? = null
    private var sentToken: String? = null
    private var pendingToken: String? = null
    private var macName: String? = null

    fun start() {
        // A stored token goes only to the Mac it was issued by; a Mac that is not known yet gets a chance to say so.
        val stored = store.pairing()?.takeIf { target.macId == null || it.macId == target.macId }
        sentToken = stored?.token
        watch.helloSent(clock.nowMs().toULong())
        val offer = linkOffer(version)
        scheduler.sendControl(LinkMessage.Hello(device.take(Messages.limits.maxDevice.toInt()), store.phoneId(), stored?.token, offer.v,
            delta = offer.delta, push = offer.push, keep = offer.keep, ptime = offer.ptime, tools = offer.tools))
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
                events(LinkEvent.Status(SessionStatus(Phase.NEEDS_CODE, target.name)))
            }
            is LinkMessage.Paired -> if (phase == Phase.NEEDS_CODE && c.token.isNotEmpty()) pendingToken = c.token
            is LinkMessage.Denied -> {
                if (phase != Phase.NEEDS_CODE) return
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
            is LinkMessage.Want -> if (phase == Phase.CONNECTED) sync.onWant(c.ids, c.base)
            is LinkMessage.Have -> if (phase == Phase.CONNECTED) sync.onHave(c.id, c.seq, c.digest)
            is LinkMessage.Notes -> if (phase == Phase.CONNECTED) sync.receiver.onNotes(c.notes)
            is LinkMessage.File -> if (phase == Phase.CONNECTED) sync.receiver.onFile(c.offer)
            is LinkMessage.FileEnd -> if (phase == Phase.CONNECTED) sync.receiver.onFileEnd(c.xfer)
            is LinkMessage.FileError -> if (phase == Phase.CONNECTED) sync.onFileError(c.xfer, c.id, c.reason)
            is LinkMessage.StrokeAck -> if (phase == Phase.CONNECTED) pump.onAck(c.id, c.ok, c.why)
            // 2. Handed to the app.
            is LinkMessage.Target -> if (phase == Phase.CONNECTED) {
                val t = c.info
                if (t == null) events(LinkEvent.Target(StreamTarget()))
                else {
                    val frame = t.frame?.toCanvas()
                    if (padOn) frame?.let { padFrame = it }
                    t.vp?.let { pump.notePlacement(t.rev, it) }
                    events(LinkEvent.Target(StreamTarget(t.note, t.sheet, t.writable, t.rev, frame, t.view?.toCanvas(), t.pageHeight, t.vp)))
                }
            }
            is LinkMessage.Layout -> if (phase == Phase.CONNECTED) events(LinkEvent.Layout(c))
            is LinkMessage.Udp -> if (phase == Phase.CONNECTED && version >= 1) {
                events(LinkEvent.Datagrams(c.port, java.lang.Long.parseUnsignedLong(c.key, 16)))
            }
            is LinkMessage.Bluetooth -> if (phase == Phase.CONNECTED && version >= 1) {
                events(LinkEvent.Bluetooth(c.service, java.lang.Long.parseUnsignedLong(c.key, 16)))
            }
            is LinkMessage.PointerState -> if (phase == Phase.CONNECTED && peerVersion >= 1) {
                val discovered = pointerStatus.version == 0
                pointerStatus = PointerStatus(c.v, c.ready && c.v == 1, c.message)
                events(LinkEvent.Pointer(pointerStatus))
                if (discovered && pointerWanted && c.v == 1) scheduler.sendControl(LinkMessage.PointerMode(1, true))
            }
            is LinkMessage.Tool -> if (phase == Phase.CONNECTED && toolsOn && c.tool.n > toolTaken) {
                toolTaken = c.tool.n
                toolPeer = c.tool.copy(n = 0, ack = null)
                events(LinkEvent.Tool(c.tool))
            }
            // 3. Not expected from a Mac (a phone's own messages, or sent in the wrong direction): a confused or hostile one is not trusted.
            is LinkMessage.Hello, is LinkMessage.Code, is LinkMessage.Viewing, is LinkMessage.Pad, is LinkMessage.PadMode, is LinkMessage.Frame,
            is LinkMessage.Scroll, is LinkMessage.Path, is LinkMessage.History, is LinkMessage.StrokeRev, is LinkMessage.PointerMode,
            is LinkMessage.Pointer -> notExpected(c)
        }
    }

    /** One line per kind of message and session, with the kind's name and nothing of what it carried. */
    private val notExpectedSeen = HashSet<String>()
    private fun notExpected(c: LinkMessage) {
        val kind = c::class.simpleName ?: "unknown"
        if (notExpectedSeen.add(kind)) events(LinkEvent.Log("not-expected-from-mac kind=$kind"))
    }

    private fun onWelcome(c: LinkMessage.Welcome) {
        // The core decides what the connection carries, from what hello offered and what this welcome says.
        val features = negotiate(linkOffer(version), LinkOffer(c.v, c.delta, c.push, c.keep, c.ptime, c.tools))
        if (features == null) {
            events(LinkEvent.Close("This Mac app speaks a different link version.", fatal = true))
            return
        }
        watch.helloDone()
        peerVersion = features.version
        stampsPointer = features.ptime
        toolsOn = features.tools
        toolTaken = -1; toolSent = 0; toolPeer = null
        val token = pendingToken
        val existing = store.pairing()
        if (token != null) store.save(Pairing(c.macId, c.mac, token))
        else if (existing != null && sentToken != null) store.save(existing.copy(macId = c.macId, macName = c.mac))
        pendingToken = null
        macName = c.mac
        phase = Phase.CONNECTED
        pump.epoch = c.epoch
        pump.control = scheduler::sendControl
        // Strokes the Mac has not confirmed go again; the pen is let in only after that, so a new stroke queues behind them.
        pump.goOnline(keep = features.keep)
        feed.enabled = true
        watch.welcome(clock.nowMs().toULong())
        events(LinkEvent.Status(SessionStatus(Phase.CONNECTED, c.mac)))
        events(LinkEvent.Tools(toolsOn))
        sync.welcome(source.list(), features.version, features.delta, features.push)
        viewing?.let { scheduler.sendControl(LinkMessage.Viewing(it)) }
        if (padOn) {
            scheduler.sendControl(LinkMessage.Pad(true)); sendPadWish(); sendTool(force = true)
            // The same pen frame as before the drop (the Mac's own default would put it back at the start).
            val frame = padFrame
            if (frame != null && version >= 1 && padWish?.local == true) scheduler.sendControl(LinkMessage.Frame(frame.toWire()))
        }
    }

    private fun sendPadWish() {
        val w = padWish ?: return
        if (version >= 1) scheduler.sendControl(LinkMessage.PadMode(w.local, w.aspect, w.read))
    }

    private fun onBye(c: LinkMessage.Bye) {
        when (c.reason) {
            "unpaired" -> {
                store.forget()
                events(LinkEvent.Close("The Mac forgot this phone. Connect again to pair.", fatal = true))
            }
            "version" -> events(LinkEvent.Close("This Mac app speaks a different link version.", fatal = true))
            else -> events(LinkEvent.Close("The Mac closed the link (${c.reason}).", fatal = false))
        }
    }

    /** The user typed the four digits the Mac shows. False if the session is not asking, or the code is not four digits. */
    fun submitCode(code: String): Boolean {
        if (phase != Phase.NEEDS_CODE || code.length != 4 || !code.all { it in '0'..'9' }) return false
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
        if (phase == Phase.CONNECTED) sync.receiver.onChunk(message)
    }

    /** The app's notes changed. */
    fun notesChanged(notes: List<NoteMeta>) = sync.update(notes)

    fun setViewing(id: String?) {
        if (viewing == id) return
        viewing = id
        if (phase == Phase.CONNECTED) scheduler.sendControl(LinkMessage.Viewing(id))
    }

    fun setPad(on: Boolean) {
        if (padOn == on) return
        padOn = on
        if (!on) padFrame = null
        if (phase == Phase.CONNECTED) { scheduler.sendControl(LinkMessage.Pad(on)); if (on) { sendPadWish(); sendTool(force = true) } }
    }

    /** The tool state this phone holds (the editor's bar, the pad's bar): sent when it differs from what the Mac holds, and first on connect. */
    fun setTool(tool: PadToolMessage) {
        val held = tool.copy(n = 0, ack = null)
        if (toolWish == held) return
        toolWish = held
        sendTool(force = false)
    }

    private fun sendTool(force: Boolean) {
        val wish = toolWish ?: return
        if (phase != Phase.CONNECTED || !toolsOn || !padOn) return
        if (!force && wish == toolPeer) return
        toolPeer = wish
        // `ack` lets the Mac see a change that crossed one of its own; the Mac's then stands, and this side takes it when it arrives.
        scheduler.sendControl(LinkMessage.Tool(wish.copy(n = ++toolSent, ack = toolTaken.coerceAtLeast(0))))
    }

    /** A path of the pad's pen under Eraser, Lasso or Typing (W.2). Dropped unless the pad is open and both sides carry `tools`. */
    fun sendPath(path: PadPath) {
        if (phase == Phase.CONNECTED && toolsOn && padOn) scheduler.sendControl(LinkMessage.Path(path))
    }

    /** The pad's Undo or Redo (W.3). */
    fun sendHistory(redo: Boolean) {
        if (phase == Phase.CONNECTED && toolsOn && padOn) scheduler.sendControl(LinkMessage.History(redo))
    }

    /** How the pad maps; sent while the pad is open, and again after a reconnect. */
    fun setPadWish(wish: PadWish?) {
        if (padWish == wish) return
        padWish = wish
        if (phase == Phase.CONNECTED && padOn) sendPadWish()
    }

    fun setPointer(on: Boolean) {
        if (pointerWanted == on) return
        pointerWanted = on
        if (phase == Phase.CONNECTED && pointerStatus.version == 1) scheduler.sendControl(LinkMessage.PointerMode(1, on))
    }

    override fun nextPointerSeq(): Long = if (phase == Phase.CONNECTED && pointerWanted && pointerStatus.ready) ++pointerSeq else 0

    override val pointerStamped: Boolean get() = stampsPointer

    /** The trackpad queue fell behind: pointer mode ends as if the app had left it (a Retry asks again; nothing old is replayed). */
    override fun pointerExpired(): Boolean {
        val was = pointerWanted && phase == Phase.CONNECTED && pointerStatus.version == 1
        pointerWanted = false
        events(LinkEvent.PointerExpired)
        return was
    }

    /** Asks the Mac for this pen frame (a finger gesture on the pad). */
    fun requestFrame(rect: CanvasRect) {
        if (phase == Phase.CONNECTED && padOn && version >= 1) scheduler.sendControl(LinkMessage.Frame(rect.toWire()))
    }

    /** Read on the pad: moves the Mac's view by canvas units and multiplies its zoom. */
    fun requestScroll(dx: Double, dy: Double, zoom: Double) {
        if (phase == Phase.CONNECTED && padOn && version >= 1 && padWish?.read == true) scheduler.sendControl(LinkMessage.Scroll(dx, dy, zoom))
    }

    /** The app's wishes survive a reconnect: [viewing] and [pad] are re-sent after the next welcome. */
    fun adopt(viewing: String?, pad: Boolean, wish: PadWish? = null, pointer: Boolean = false, frame: CanvasRect? = null, tool: PadToolMessage? = null) {
        this.toolWish = tool?.copy(n = 0, ack = null)
        this.padFrame = if (pad) frame else null
        this.pointerWanted = pointer
        this.viewing = viewing
        this.padOn = pad
        this.padWish = wish
    }
}

/**
 * The answer to [ping], read at [gotNs] and written at [sentNs] (this phone's clock): `now` in whole ms for an older Mac, and both
 * times in µs, so the Mac can leave the time the ping waited here out of its round trip and clock offset (deepen-link-v2 L.0).
 */
internal fun pong(ping: LinkMessage.Ping, gotNs: Long, sentNs: Long) =
    LinkMessage.Pong(ping.id, ping.at, sentNs / 1_000_000, gotUs = gotNs / 1_000, nowUs = sentNs / 1_000)
