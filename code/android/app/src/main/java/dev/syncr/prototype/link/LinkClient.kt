package dev.syncr.prototype.link

import dev.syncr.core.DecodedMessage
import dev.syncr.core.LinkMessage
import dev.syncr.core.LinkRole
import dev.syncr.core.LinkTimings
import dev.syncr.core.LinkWatch
import dev.syncr.core.PadPath
import dev.syncr.core.SyncMemory
import dev.syncr.core.WatchAction
import dev.syncr.core.WatchClose
import dev.syncr.core.WatchPass
import java.io.File
import java.io.IOException
import java.net.InetSocketAddress
import java.net.Socket
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.ExecutionException
import java.util.concurrent.atomic.AtomicReference
import java.util.concurrent.locks.LockSupport

const val SEND_BUFFER_BYTES = 128 * 1024

/** Opens the byte stream: TCP, or for [Endpoint.bluetooth] a sealed Bluetooth channel. Blocks; interrupted when the attempt is given up. */
fun interface Transport {
    fun connect(endpoint: Endpoint, timeoutMs: Int): Socket

    companion object {
        val TCP = Transport { endpoint, timeoutMs ->
            Socket().apply {
                tcpNoDelay = true
                // A small send buffer: a pen frame queues behind at most this much of a note copy, not megabytes.
                sendBufferSize = SEND_BUFFER_BYTES
                connect(InetSocketAddress(endpoint.host, endpoint.port), timeoutMs)
            }
        }
    }
}

class ClientConfig(
    val device: String,
    val store: PairingStore,
    val source: NoteSource,
    val clock: Clock,
    val tempDir: File,
    val out: PreviewOut,
    val feed: PenFeed,
    val log: (String) -> Unit,
    val transport: Transport = Transport.TCP,
    val connectTimeoutMs: Int = 1_500,
    /** Silence that ends an idle connection (the Mac pings every 2 s). */
    val staleMs: Long = LINK_TIMINGS.deadIdleMs.toLong(),
    /** Silence that ends a connection with a pad, the pointer or a note transfer open: any inbound byte counts as life. */
    val staleActiveMs: Long = LINK_TIMINGS.deadActiveMs.toLong(),
    /** A `hello` the Mac never answers. */
    val helloAnswerMs: Long = LINK_TIMINGS.helloUnansweredMs.toLong(),
    /** After a network change the Mac gets this long to answer a ping before the connection is called dead. */
    val probeMs: Long = LINK_TIMINGS.probeMs.toLong(),
    /** A dropped connection that comes back within this long changes nothing the owner sees; later it reads "Reconnecting". */
    val statusHoldMs: Long = 2_000,
    /** The status shown to the owner changes at most this often. */
    val statusGapMs: Long = 1_000,
    val backoff: Backoff = Backoff(),
    /** Finished pad strokes kept (on disk) until the Mac confirms them; the app shares one across the clients that come and go with the foreground. */
    val delivery: StrokeDelivery = StrokeDelivery.scratch(),
    /** Stroke IDs for the pen side, topped up on the link thread. */
    val ids: IdPool? = null,
    /** Read on the link worker, never the pen thread. */
    val latencyContext: () -> String = { "radio=host/unavailable" },
    /** False keeps every preview frame on the connection alone (tests of the single path). */
    val datagrams: Boolean = true,
    /** Bluetooth ink v1: opens the third carrier when the Mac offers it; null keeps it off (tests, phones without it). */
    val bluetooth: InkCarrierFactory? = null,
    /** Disk reads and writes of note transfers (tests slow them down). */
    val disk: BulkDisk = BulkDisk.REAL,
    /** The longest this phone's own slow disk (the reader held, see [LinkClient]) keeps the watchdog from counting the Mac's silence. */
    val diskForgivenMs: Long = LINK_TIMINGS.diskForgiveMs.toLong(),
    /** What outlives a connection in note sync (operation sets whose copy gained nothing); the app shares one across the clients that come and go. */
    val syncMemory: SyncMemory = SyncMemory(),
    /** What the app wants from the link (pad, pad wish, frame, tool, pointer, viewing): the app's one store, shared by every client it makes. */
    val wishes: LinkWishes = LinkWishes(),
) {
    /** The core's timings with this config's overrides (tests shorten them): what the dead-link watch runs on. */
    fun timings(): LinkTimings = LINK_TIMINGS.copy(
        deadIdleMs = staleMs.toULong(), deadActiveMs = staleActiveMs.toULong(), helloUnansweredMs = helloAnswerMs.toULong(),
        probeMs = probeMs.toULong(), diskForgiveMs = diskForgivenMs.toULong(),
    )
}

/**
 * The socket of the second path for preview frames. The connection carries every frame in order and is never skipped; the same
 * frames go as datagrams as well, each with the one before it, so the Mac can draw on through a stall of the connection (a lost
 * packet holds everything behind it until it is sent again). The Mac hands each frame on once, from whichever path brings it first.
 * The core builds and numbers the datagrams ([PreviewOut.secondPath]); this only sends them. Link thread only. A failure only means
 * the connection carries on alone.
 */
internal class DatagramPath(host: java.net.InetAddress, port: Int) {
    private val socket = java.net.DatagramSocket().apply {
        connect(java.net.InetSocketAddress(host, port))
        // Expedited forwarding: Wi-Fi sends it in its voice queue, ahead of ordinary traffic.
        try { trafficClass = 0xB8 } catch (_: java.net.SocketException) { }
    }
    private val packet = java.net.DatagramPacket(ByteArray(0), 0)
    private var failures = 0
    var sent = 0L
        private set

    /** Sends [length] bytes of [bytes] from [offset] as one datagram; before the same frame's write to the connection. */
    fun send(bytes: ByteArray, offset: Int, length: Int) {
        if (failures > 8) return
        packet.setData(bytes, offset, length)
        try {
            socket.send(packet)
            sent++
            failures = 0
        } catch (_: IOException) { failures++ }
    }

    fun close() { socket.close() }
}

/**
 * One foreground period of the link: a link thread that connects to the Mac, runs a [LinkSession], and reconnects after
 * at once, 0.5, 1, 2, 4, 8 then every 10 seconds while the phone is paired, and at once whenever [kick] says the network changed. A reader thread turns bytes into messages; everything
 * else, including every write, happens on the link thread. Public calls are safe from any thread and only enqueue.
 *
 * Nothing here is reachable from the pen: strokes arrive through [PenFeed] and are written when the link thread gets to
 * them. A dead or slow Mac fills the ring, which drops preview, and local ink never notices.
 */
class LinkClient(
    private val cfg: ClientConfig,
    /** Where to look for the paired Mac when nothing was chosen by hand (discovery, last address). */
    private val endpointFor: (Pairing) -> Endpoint?,
    /** The app's one callback (see [LinkEvent]): link thread. */
    private val listener: (LinkEvent) -> Unit,
) : LinkLoop {
    @Volatile private var running = false
    private var thread: Thread? = null
    private val inbox = ConcurrentLinkedQueue<Runnable>()
    private val helpers = java.util.concurrent.Executors.newSingleThreadExecutor { r -> Thread(r, "syncr-link-io").apply { isDaemon = true } }
    /** Note transfers' disk reads, writes and hashing: never on the link thread, where they would hold up pen frames. */
    private val files = java.util.concurrent.Executors.newSingleThreadExecutor { r -> Thread(r, "syncr-link-files").apply { isDaemon = true } }
    /** Mac files merged into the library: a merge can wait seconds for the editor, and must not hold up exports for pushes. */
    private val applier = java.util.concurrent.Executors.newSingleThreadExecutor { r -> Thread(r, "syncr-link-apply").apply { isDaemon = true } }
    private val chosen = AtomicReference<Endpoint?>()
    private val backoff = cfg.backoff
    @Volatile private var kicked = false
    /** Why the connection ended, for the one line it leaves. */
    @Volatile private var cause = ""
    private val gate = StatusGate()

    // Connection state: the link thread owns it; [socket] is also closed from other threads.
    @Volatile private var socket: Socket? = null
    @Volatile private var session: LinkSession? = null
    @Volatile private var lastInbound = 0L
    @Volatile private var currentSync: SyncEngine? = null
    @Volatile private var welcomed = false
    private var closeReason: String? = null
    private var fatal = false
    @Volatile private var halted = false
    @Volatile private var connectedAt = 0L
    private var connId = 0
    @Volatile private var closing = false

    /** A change of what the app wants goes to the session in the inbox's order, behind the app's commands queued before it. */
    private val wishTask = Runnable { session?.wishesChanged() }
    private val wishWake = Runnable { post(wishTask) }
    @Volatile private var currentScheduler: SendScheduler? = null
    /** This connection's stream writer (link thread sets it; the disconnect line reads it). */
    @Volatile private var currentStream: StreamWriter? = null
    @Volatile private var lastFileInbound = 0L
    private var datagrams: DatagramPath? = null
    /** Bluetooth ink v1: this connection's third carrier, its key, and the payload the core was last told. Link thread. */
    private var carrier: InkCarrier? = null
    private var carrierKey = 0L
    private var carrierSeal: InkSeal? = null
    private var carrierPayload = 0
    /** The Mac's newest Bluetooth offer on this connection. Link thread. */
    private var bluetoothOffer: LinkEvent.Bluetooth? = null

    private val latency = LatencyLog(cfg.latencyContext) { cfg.log(it) }
    private var lastStatusLine: String? = null
    private val pump = FeedPump(cfg.feed, cfg.out, cfg.clock, cfg.log, cfg.delivery)
    private val wake = Runnable { thread?.let { LockSupport.unpark(it) } }

    val latencyLog: LatencyLog get() = latency

    /** The current session's epoch, and how many preview frames the link thread has queued, for the probe. */
    val epoch: Long get() = pump.epoch
    val framesQueued: Int get() = pump.framesQueued

    /** Pad strokes sent and not yet confirmed by the Mac, for the probe. */
    val keptStrokes: Int get() = cfg.delivery.waiting

    fun start() {
        if (running) return
        running = true
        // After a foreground that ended, a stroke drawn while this client finds the Mac again is kept like any other.
        cfg.feed.enabled = cfg.delivery.welcomed
        cfg.feed.wake = wake
        cfg.wishes.changed = wishWake
        // The pen's frames leave on this thread: it must not wait behind sync or UI work for a core.
        thread = Thread(::run, "syncr-link").apply { isDaemon = true; priority = Thread.MAX_PRIORITY; start() }
        Thread(::watchdog, "syncr-link-watchdog").apply { isDaemon = true; start() }
    }

    /** Stops the link thread. It winds down on its own; [wait] joins it (tests). */
    fun stop(wait: Boolean = false) {
        running = false
        if (cause.isEmpty()) cause = "stopped"
        // The pen's ring is shared with whichever client starts next: hand it back before this thread winds down.
        cfg.feed.wake = null
        cfg.feed.enabled = false
        if (cfg.wishes.changed === wishWake) cfg.wishes.changed = null
        val stopping = socket
        if (welcomed && stopping != null) {
            // Give the worker a bounded chance to send pad-off. Never wait on the UI/pen thread.
            Thread({
                try { Thread.sleep(200) } catch (_: InterruptedException) { }
                try { stopping.close() } catch (_: IOException) { }
            }, "syncr-link-close").apply { isDaemon = true; start() }
        } else closeSocket()
        wake.run()
        helpers.shutdown()
        files.shutdown()
        applier.shutdown()
        if (wait) thread?.join(2_000)
    }

    /** Connect to [endpoint] now (a Mac picked by hand). Replaces a connection to another Mac. */
    fun connect(endpoint: Endpoint) {
        halted = false
        chosen.set(endpoint)
        if (welcomed || session != null) { cause = "replaced by a Mac chosen by hand"; closeSocket() }
        wake.run()
    }

    /**
     * The network changed under the link (Wi-Fi came back, the address or route changed), or the app came to the front. Waiting
     * out a retry delay is then pointless: connect at once. A connection that is up is asked to prove itself: the Mac gets
     * [ClientConfig.probeMs] to answer a ping, or the connection is closed and made again (the core's watch decides).
     */
    fun networkChanged() {
        if (welcomed) session?.watch?.networkChanged(cfg.clock.nowMs().toULong()) else kick()
    }

    /** Retry now, whatever the delay is. */
    fun kick() {
        kicked = true
        wake.run()
    }

    /** The four digits the Mac showed. */
    fun submitCode(code: String) = post { session?.submitCode(code) }

    /** Deletes the stored pairing and drops the connection. */
    fun forget() {
        cfg.store.forget()
        chosen.set(null)
        cause = "forgotten"
        closeSocket()
        wake.run()
    }

    fun notesChanged(notes: List<NoteMeta>) = post { session?.notesChanged(notes) }

    fun deleted(note: dev.syncr.core.GoneNote) = post { session?.deleted(note) }

    /** What the app wants from the link: the store this client was given. */
    val wishes: LinkWishes get() = cfg.wishes

    fun requestFrame(rect: CanvasRect) = post { session?.requestFrame(rect) }

    /** tablet-tools-v1: the pad's paths and history. Dropped unless both sides carry `tools`. */
    fun sendPath(path: PadPath) = post { session?.sendPath(path) }

    fun sendHistory(redo: Boolean) = post { session?.sendHistory(redo) }

    /**
     * The trackpad's UI thread: straight into the connection's one queue, stamped now; the link thread judges its age when it writes it
     * ([SendScheduler.queuePointer]). A packet never outlives its connection: each one has its own scheduler.
     */
    fun pointerInput(input: PointerInput) {
        if (!cfg.wishes.now.pointer || !input.valid()) return
        currentScheduler?.queuePointer(input)
    }

    /** Any thread: Bluetooth was turned on or off, or allowed, on this phone; the open connection takes it up at once. */
    fun bluetoothChanged() = post { bluetoothOffer?.let(::openCarrier) }

    /** Link thread: the carrier for the Mac's newest [offer] in place of any before it. */
    private fun openCarrier(offer: LinkEvent.Bluetooth) {
        val factory = cfg.bluetooth ?: return cfg.log("Mac offers Bluetooth for live ink; off on this phone")
        carrier?.close()
        if (carrierPayload != 0) { carrierPayload = 0; cfg.out.bluetoothPath(carrierKey, 0) }
        val seal = carrierSeal?.takeIf { carrierKey == offer.key } ?: InkSeal(cfg.store.pairing()?.token.orEmpty(), offer.key)
        carrierSeal = seal
        carrierKey = offer.key
        carrier = factory.open(offer.service, seal, cfg.log)
        cfg.log(if (carrier != null) "third path: looking for the Mac by Bluetooth" else "third path unavailable; Wi-Fi carries on")
    }

    // ---- LinkLoop ----

    override fun post(task: Runnable) {
        inbox.add(task)
        wake.run()
    }

    override fun background(task: Runnable) {
        try { helpers.execute(task) } catch (_: java.util.concurrent.RejectedExecutionException) { }
    }

    // ---- What the session reports ----

    private fun status(status: SessionStatus) = gate.offer(status)

    /**
     * What the owner is told about the connection, calmed (link K.5): a connection that dropped and is back within
     * [ClientConfig.statusHoldMs] shows no change at all; a longer one shows one "Reconnecting" status until it is back, however
     * often the attempts fail and restart under it; and nothing changes more than once per [ClientConfig.statusGapMs]. A state the
     * owner must act on (a code, a refusal, a stop) is shown at once. Link thread only.
     */
    private inner class StatusGate {
        private var shown: SessionStatus? = null
        private var shownAt = 0L
        private var pending: SessionStatus? = null
        /** When a connection the owner saw as up was lost; 0 while it is up or was never up. */
        private var downSince = 0L
        private var macName: String? = null

        fun offer(s: SessionStatus, immediate: Boolean = false) {
            val now = cfg.clock.nowMs()
            if (s.macName != null) macName = s.macName
            if (s.phase == Phase.CONNECTED) { pending = null; downSince = 0; publish(s, now); return }
            if (immediate || s.phase == Phase.NEEDS_CODE || shown == null) { pending = null; downSince = 0; publish(s, now); return }
            if (shown?.phase == Phase.CONNECTED && downSince == 0L) downSince = now
            pending = s
            tick()
        }

        fun tick() {
            val p = pending ?: return
            val now = cfg.clock.nowMs()
            if (downSince != 0L) {
                if (now - downSince < cfg.statusHoldMs) return
                pending = null
                publish(SessionStatus(Phase.CONNECTING, macName, message = "Reconnecting to ${macName ?: "the Mac"}…"), now)
            } else if (now - shownAt >= cfg.statusGapMs) { pending = null; publish(p, now) }
        }

        private fun publish(s: SessionStatus, now: Long) {
            if (s == shown) return
            shown = s; shownAt = now
            val line = linkStatusLine(s)
            if (line != lastStatusLine) { cfg.log(line); lastStatusLine = line }
            listener(LinkEvent.Status(s))
        }
    }

    /** The session is over on the Mac's say-so or ours: the loop ends and [run] decides whether to try again. */
    private fun close(reason: String, fatal: Boolean) {
        closeReason = reason
        this.fatal = fatal
        if (cause.isEmpty()) cause = if (fatal) "fatal: $reason" else "bye: $reason"
        closing = true
    }

    /**
     * Every event of one connection's session (deepen-link-v2 R.4). What the client owns it decides here: the welcome edge, the
     * calmed status, closing and the second path; the rest goes to the app as it came.
     */
    private fun onSessionEvent(event: LinkEvent, endpoint: Endpoint, socket: Socket) {
        when (event) {
            is LinkEvent.Status -> {
                if (event.status.phase == Phase.CONNECTED && !welcomed) {
                    welcomed = true
                    kicked = false
                    listener(LinkEvent.Connected(endpoint))
                }
                status(event.status)
            }
            is LinkEvent.Target -> {
                cfg.log(targetLine(event.target))
                listener(event)
            }
            is LinkEvent.Close -> close(event.reason, event.fatal)
            is LinkEvent.Datagrams -> {
                if (!cfg.datagrams || datagrams != null) return
                datagrams = try { DatagramPath(socket.inetAddress, event.port) } catch (e: Exception) { null }
                if (datagrams != null) cfg.out.secondPath(event.key)
                cfg.log(if (datagrams != null) "second path on: preview frames also go as datagrams to port ${event.port}" else "second path unavailable; the connection carries on alone")
            }
            is LinkEvent.Bluetooth -> {
                bluetoothOffer = event
                openCarrier(event)
            }
            is LinkEvent.Log -> cfg.log(event.line)
            is LinkEvent.Pointer, is LinkEvent.Tool, is LinkEvent.Layout, is LinkEvent.Selection, LinkEvent.Paper, is LinkEvent.Gone,
            is LinkEvent.Connected, is LinkEvent.Wanted, is LinkEvent.Delivered -> listener(event)
        }
    }

    // ---- The link thread ----

    private fun run() {
        while (running) {
            val explicit = chosen.getAndSet(null)
            val pairing = cfg.store.pairing()
            val endpoint = explicit ?: if (!halted && pairing != null) endpointFor(pairing) else null
            if (endpoint == null) {
                if (pairing == null || halted) status(listenerIdle())
                else status(SessionStatus(Phase.CONNECTING, pairing.macName, message = "Looking for ${pairing.macName}…"))
                kicked = false // nothing to connect to yet: a kick has no use, and left set it would end the wait below at once
                idle(500)
                continue
            }
            val startedAt = cfg.clock.nowMs()
            val reached = connectOnce(endpoint)
            if (!running) break
            // A welcome proves the path works, so the ladder starts again: at once after a session that lasted, after half a second
            // after one that dropped straight away. Only attempts that fail climb it.
            if (reached) backoff.afterWelcomedSession(cfg.clock.nowMs() - startedAt >= Backoff.STABLE_MS)
            // A paired phone keeps trying; one that was never paired waits to be told.
            val retry = cfg.store.pairing() != null && !fatal && chosen.get() == null
            if (fatal) halted = true
            status(SessionStatus(Phase.IDLE, message = closeReason ?: "The connection to the Mac closed."), immediate = fatal || !retry)
            if (retry) {
                val wait = if (kicked) { kicked = false; backoff.reset(); 0L } else backoff.nextMs()
                if (wait > 0) cfg.log("reconnect in ${wait}ms")
                idle(wait)
                // Woken by a kick part-way through the wait: the network changed, so the ladder starts again.
                if (kicked) { kicked = false; backoff.reset() }
            } else {
                if (!halted) status(SessionStatus(Phase.IDLE, message = closeReason), immediate = true)
                kicked = false
                idle(200)
            }
        }
        status(SessionStatus(Phase.IDLE, message = closeReason ?: "foreground ended or link disabled"), immediate = true)
    }

    private fun status(status: SessionStatus, immediate: Boolean) = gate.offer(status, immediate)

    private fun listenerIdle() = SessionStatus(Phase.IDLE, message = closeReason)

    /** Sleeps up to [ms], but wakes for a user choice, a [kick] or a stop. Meanwhile the pen is still heard (strokes are kept). */
    private fun idle(ms: Long) {
        val until = cfg.clock.nowNs() + ms * 1_000_000
        while (running && chosen.get() == null && !kicked) {
            val left = until - cfg.clock.nowNs()
            if (left <= 0) return
            idleStep(left)
        }
    }

    private fun idleStep(ns: Long = Long.MAX_VALUE) {
        drainInbox()
        gate.tick()
        if (cfg.delivery.welcomed) { cfg.ids?.topUp(); pump.pump() }
        LockSupport.parkNanos(minOf(ns, 100_000_000L))
    }

    private fun drainInbox() {
        while (true) {
            val task = inbox.poll() ?: return
            try { task.run() } catch (e: Exception) { cfg.log("link task failed: ${e.javaClass.simpleName}") }
        }
    }

    /** Writes to the socket, from the writer thread, and now and then the reader's pong: one message is never torn by another. */
    private class Writer(private val out: java.io.OutputStream) {
        private val lock = java.util.concurrent.locks.ReentrantLock()

        fun write(message: ByteArray) {
            lock.lock()
            try { out.write(Wire.frame(message)); out.flush() } finally { lock.unlock() }
        }

        /** Live ink comes framed from the core: its bytes go as they are, with no copy to add the length. */
        fun write(bytes: ByteArray, streamLen: Int, framed: Boolean) {
            if (!framed) return write(bytes)
            lock.lock()
            try { out.write(bytes, 0, streamLen); out.flush() } finally { lock.unlock() }
        }

        /** From another thread, and only when the link thread is not mid-write (a pong must not wait behind a stalled write). */
        fun tryWrite(message: ByteArray): Boolean {
            if (!lock.tryLock()) return false
            return try { out.write(Wire.frame(message)); out.flush(); true } catch (_: IOException) { false } finally { lock.unlock() }
        }
    }

    /** Counts every byte that arrives, not every whole message: a long copy on a slow link is alive. */
    private inner class LifeInput(private val inner: java.io.InputStream) : java.io.InputStream() {
        override fun read(): Int = inner.read().also { if (it >= 0) lastInbound = cfg.clock.nowMs() }
        override fun read(b: ByteArray, off: Int, len: Int): Int = inner.read(b, off, len).also { if (it > 0) lastInbound = cfg.clock.nowMs() }
        override fun available(): Int = inner.available()
    }

    /**
     * The transport's connect, on a thread of its own: finding the Mac by Bluetooth takes seconds, and meanwhile the pen is heard and a
     * stop or another choice of Mac is taken at once.
     */
    private fun open(endpoint: Endpoint): Socket {
        val opened = CompletableFuture<Socket>()
        val opener = Thread({
            try {
                val s = cfg.transport.connect(endpoint, cfg.connectTimeoutMs)
                if (!opened.complete(s)) s.close()
            } catch (e: Exception) { opened.completeExceptionally(e) }
            wake.run()
        }, "syncr-link-open").apply { isDaemon = true; start() }
        while (!opened.isDone) {
            if ((!running || chosen.get() != null) && opened.completeExceptionally(IOException("Stopped looking."))) opener.interrupt()
            else idleStep()
        }
        return try { opened.get() } catch (e: ExecutionException) { throw e.cause as? IOException ?: IOException(e.cause) }
    }

    /** Runs one connection to its end. True when it got as far as `welcome`. */
    private fun connectOnce(endpoint: Endpoint): Boolean {
        closeReason = null
        fatal = false
        closing = false
        welcomed = false
        cause = ""
        status(SessionStatus(Phase.CONNECTING, endpoint.name, message = if (endpoint.bluetooth) "Looking for $endpoint…" else "Connecting to $endpoint…"))
        val s = try {
            open(endpoint)
        } catch (e: IOException) {
            closeReason = if (endpoint.bluetooth) e.message else "Couldn't reach $endpoint. Check Syncr is open on the Mac."
            cfg.log("disconnect cause=connect ${e.javaClass.simpleName} to $endpoint")
            return false
        }
        try { s.tcpNoDelay = true } catch (_: IOException) { }
        socket = s
        val scheduler = SendScheduler(cfg.out, pump, cfg.clock)
        scheduler.wake = wake
        scheduler.log = cfg.log
        if (endpoint.bluetooth) scheduler.pointerGapNs = BLUETOOTH_POINTER_GAP_NS
        pump.reset()
        val sync = SyncEngine(cfg.source, scheduler, this, cfg.clock, cfg.tempDir, cfg.log, { id, seq -> listener(LinkEvent.Delivered(id, seq)) }, { ids -> listener(LinkEvent.Wanted(ids)) }, disk = cfg.disk, files = files, applier = applier, memory = cfg.syncMemory)
        currentSync = sync
        val watch = LinkWatch.withTimings(LinkRole.PHONE, cfg.timings(), cfg.clock.nowMs().toULong())
        val sess = LinkSession(cfg.device, cfg.store, endpoint, scheduler, sync, pump, cfg.feed, cfg.clock, latency, cfg.source, { onSessionEvent(it, endpoint, s) }, watch, cfg.wishes)
        session = sess
        currentScheduler = scheduler // the trackpad queues straight into it from here on
        lastInbound = cfg.clock.nowMs()
        val writer = try { Writer(s.getOutputStream()) } catch (e: IOException) { closeSocket(); return false }
        // The stream's own thread: a write the Wi-Fi holds up never stops this thread pumping pen frames to the other paths.
        val stream = StreamWriter({ item -> writeItem(writer, item) }, clock = cfg.clock)
        // The link thread asks for room before it takes a message, and the writer wakes it when room comes (improve-v1 P3).
        stream.onRoom = wake
        scheduler.room = stream::room
        currentStream = stream
        val id = ++connId
        connectedAt = cfg.clock.nowMs()
        val reader = Thread({ readLoop(s, sess, id, writer, sync.receiver) }, "syncr-link-reader").apply { isDaemon = true }

        var loggedStrokes = pump.strokesEnded
        var padSentOn = false
        try {
            sess.start()
            reader.start()
            cfg.ids?.topUp()
            var parked = false
            while (running && !closing && !s.isClosed) {
                val tap = LinkTaps.tap
                tap?.pass(cfg.clock.nowNs(), parked)
                parked = false
                stream.failure?.let { throw it }
                stream.drainWritten { w ->
                    pump.onFrameWritten(w.body, w.queuedPreview, w.poppedNs, w.writtenNs)?.let { latency.penFrame(pump.lastEventToPumpUs, it) }
                    if (pump.strokesEnded != loggedStrokes && w.queuedPreview == 0L) {
                        loggedStrokes = pump.strokesEnded
                        latency.report("stroke $loggedStrokes")
                    }
                }
                drainInbox()
                carrier?.let { c ->
                    val p = c.payload
                    if (p != carrierPayload) {
                        carrierPayload = p
                        cfg.out.bluetoothPath(carrierKey, p)
                        cfg.log(if (p > 0) "third path on: preview frames also go by Bluetooth, payload $p" else "third path paused: ${c.status}")
                    }
                }
                gate.tick()
                sync.tick()
                val message = scheduler.poll()
                if (message == null) {
                    cfg.ids?.topUp()
                    LockSupport.parkNanos(if (scheduler.holdNs > 0) scheduler.holdNs else 50_000_000L)
                    if (PenTrace.enabled) PenTrace.wokeNs = cfg.clock.nowNs()
                    parked = true
                    continue
                }
                val poppedNs = if (PenTrace.enabled && message.body != 0) cfg.clock.nowNs() else 0L
                // The core numbers preview frames from welcome, as the Mac does, and puts the datagram after the frame's bytes.
                if (message.datagramLen > 0) datagrams?.send(message.bytes, message.streamLen, message.datagramLen)
                var bt: Byte = 0
                var bt0 = 0L
                var bt1 = 0L
                if (message.bluetoothLen > 0) {
                    if (tap != null) bt0 = cfg.clock.nowNs()
                    val took = carrier?.offer(message.bytes, message.streamLen + message.datagramLen, message.bluetoothLen) == true
                    if (tap != null) { bt = if (took) 1 else 2; bt1 = cfg.clock.nowNs() }
                }
                // Bluetooth only: a live frame goes by the carrier alone. The stream shares its radio, and the stroke's commit brings the rest.
                if (endpoint.bluetooth && message.body != 0) { pump.onFrameWritten(message.body, message.queuedPreview); continue }
                // Every array the scheduler hands out is new, so the queue keeps it as it is; only the holder is reused. The scheduler took it
                // only with room in its lane, so this never waits.
                stream.put(
                    StreamWriter.Item(
                        message.bytes, message.streamLen, message.framed, message.body, message.number, message.queuedPreview, poppedNs,
                        message.datagramLen > 0 && datagrams != null, bt, bt0, bt1, message.alone, message.restamp,
                    ),
                )
                // The typed message the scheduler just encoded: nothing parses its own output.
                val sent = scheduler.lastControl
                if (sent is LinkMessage.Pad) {
                    padSentOn = sent.on
                    cfg.log("pad ${if (sent.on) "on" else "off"} sent")
                }
            }
        } catch (e: IOException) {
            if (cause.isEmpty()) cause = "io: ${e.javaClass.simpleName}"
            if (closeReason == null && running && !closing) closeReason = "Lost the connection to the Mac."
        } catch (e: RuntimeException) {
            cfg.log("link session failed: ${e.javaClass.simpleName}")
            if (cause.isEmpty()) cause = "error: ${e.javaClass.simpleName}"
            closeReason = "Something went wrong with the Mac link. If it stays, turn the link off and on."
        } finally {
            // What is queued goes first, briefly: then the queue ends, and a write still in flight ends with the socket.
            if (!running && welcomed && padSentOn && !s.isClosed) stream.flush(STOP_FLUSH_MS)
            stream.stop()
            if (!running && welcomed && padSentOn && !s.isClosed) {
                try {
                    writer.write(LinkMessage.Pad(false).encode())
                    cfg.log("pad off sent")
                } catch (_: IOException) { cfg.log("pad off not sent reason=connection closed") }
            }
            if (welcomed) logDisconnect(scheduler)
            currentStream = null
            // After stop() the ring and the core's queue may already belong to the next client: leave them alone.
            val owner = cfg.feed.wake === wake
            // The pad goes on collecting strokes while the link is made again.
            if (owner) cfg.feed.enabled = running && cfg.delivery.welcomed
            connId++
            closeSocket()
            datagrams?.let { cfg.log("second path closed datagrams=${it.sent}"); it.close() }
            datagrams = null
            carrier?.let { cfg.log("third path closed: ${it.status}"); it.close() }
            carrier = null
            carrierPayload = 0
            bluetoothOffer = null
            session = null
            currentScheduler = null
            currentSync = null
            sync.close()
            scheduler.clearControl()
            if (owner) pump.reset()
            if (latency.roundTrip.size() + latency.penToWrite.size() > 0) latency.report("session")
        }
        if (closeReason == null && running && welcomed) closeReason = "Lost the connection to the Mac."
        return welcomed
    }

    /** The one line a lost connection leaves (K.7): why, how long it had been quiet, what was waiting, and how the radio was. No content. */
    private fun logDisconnect(scheduler: SendScheduler) {
        val now = cfg.clock.nowMs()
        val why = cause.ifEmpty { if (running) "unknown" else "stopped" }
        cfg.log(
            "disconnect cause=$why since-inbound=${now - lastInbound}ms up=${now - connectedAt}ms " +
                "queued=control/${scheduler.queuedControl()} preview/${cfg.out.queuedPreviewBytes()}B file/${scheduler.queuedFileChunks()}chunks " +
                "stream/${currentStream?.dropped ?: 0}msgs deepest/${currentStream?.deepest ?: 0} " +
                "kept-strokes=${cfg.delivery.counts().waiting} refused=${cfg.delivery.counts().refused} ${cfg.latencyContext()}",
        )
    }

    /**
     * Writer thread: one message to the socket. The hitch tap's stamps are taken around the socket write itself, so its record of
     * a long write is the stream's and no longer stops the link thread; the tap's own messages after a stroke's End go next, in order.
     */
    private fun writeItem(writer: Writer, item: StreamWriter.Item) {
        val tap = if (item.body != 0) LinkTaps.tap else null
        val start = if (tap != null) cfg.clock.nowNs().also { tap.writing(item.body, item.number, it) } else 0L
        val again = item.restamp
        if (again != null) writer.write(again()) else writer.write(item.bytes, item.streamLen, item.framed)
        item.writtenNs = cfg.clock.nowNs()
        if (tap != null) {
            if (item.bluetooth != 0.toByte()) tap.bluetooth(item.number, item.bluetooth == 1.toByte(), item.bluetoothStartNs, item.bluetoothEndNs)
            tap.written(item.body, item.number, start, item.writtenNs, item.datagram)?.forEach { writer.write(it) }
        }
    }

    private fun readLoop(s: Socket, sess: LinkSession, id: Int, writer: Writer, files: SyncReceiver) {
        try {
            val input = LifeInput(s.getInputStream())
            while (!s.isClosed) {
                val message = Wire.read(input)
                lastInbound = cfg.clock.nowMs()
                if (Wire.kind(message) == Wire.KIND_FILE) {
                    lastFileInbound = lastInbound
                    files.posting(message.size)
                    post {
                        try { if (id == connId) sess.onFileChunk(message) } finally { files.taken(message.size) }
                    }
                    // The disk is behind: stop reading until it catches up, so a big note never piles up in memory.
                    waitForDisk(s, files)
                    continue
                }
                if (Wire.kind(message) != Wire.KIND_CONTROL) continue // the Mac sends no preview or stroke-commit frames
                var decoded: DecodedMessage? = null
                try { decoded = Messages.decode(message) } catch (e: LinkProtocolException) {
                    post { if (id == connId) { if (cause.isEmpty()) cause = "protocol"; close("The Mac sent something this phone could not read (${e.message}).", fatal = false) } }
                }
                if (decoded != null && decoded.skipped > 0u) cfg.log("skipped ${decoded.skipped} malformed list entries in ${decoded.message?.let { it::class.simpleName } ?: decoded.ignored}")
                val control = decoded?.message ?: continue
                // A ping is answered here, not on the link thread: a long merge or a busy queue there must not look like a dead phone.
                // Its read time goes with it either way, so the Mac can leave a wait on the link thread out of the clock offset.
                val readNs = if (control is LinkMessage.Ping) cfg.clock.nowNs() else 0L
                if (control is LinkMessage.Ping && welcomed && writer.tryWrite(pong(control, readNs, cfg.clock.nowNs()).encode())) continue
                post {
                    if (id != connId) return@post // a connection that has since ended
                    sess.onControl(control, readNs)
                }
            }
        } catch (e: LinkProtocolException) {
            post { if (id == connId) { if (cause.isEmpty()) cause = "protocol"; close("The Mac sent something this phone could not read (${e.message}).", fatal = false) } }
        } catch (e: IOException) {
            post { if (id == connId) { if (cause.isEmpty()) cause = "io: ${e.javaClass.simpleName}"; if (closeReason == null) closeReason = "Lost the connection to the Mac."; closing = true } }
        }
    }

    /**
     * Holds the reader while the disk is more than [SyncReceiver.MAX_BACKLOG] behind. Not reading is this phone's doing, not the
     * Mac's: the watchdog passes the hold to the core's watch, which counts none of that stretch (up to [ClientConfig.diskForgivenMs],
     * so a disk that never recovers still ends the link). The Mac's pings sit unread in the socket meanwhile; the phone's own pings
     * leave from the watchdog and never wait on this disk, so the Mac sees a live phone.
     */
    private fun waitForDisk(s: Socket, files: SyncReceiver) {
        while (files.unwritten > SyncReceiver.MAX_BACKLOG && !s.isClosed && running) LockSupport.parkNanos(2_000_000L)
    }

    private fun closeSocket() {
        val s = socket
        socket = null
        try { s?.close() } catch (_: IOException) { }
    }

    /**
     * Runs the core's watch (deepen-link P.2) every [LinkTimings.watchPassMs]: it says when to ping and when a connection that has
     * gone quiet is dead. With a pad, the pointer, the pen or a note on its way (either direction) the limit is the short one;
     * any byte received counts. A pass of this thread that came late says nothing about the Mac (the whole app was stalled), and
     * the watch forgives that stretch.
     */
    private fun watchdog() {
        val passMs = LINK_TIMINGS.watchPassMs.toLong()
        while (running) {
            try { Thread.sleep(passMs) } catch (_: InterruptedException) { return }
            val sess = session ?: continue
            if (socket == null) continue
            val sync = currentSync
            val now = cfg.clock.nowMs()
            val pen = cfg.feed.enabled && pump.penActive()
            val diskHeld = sync != null && sync.receiver.unwritten > SyncReceiver.MAX_BACKLOG
            val w = cfg.wishes.now
            val action = sess.watchPass(WatchPass(now.toULong(), lastInbound.toULong(), lastFileInbound.toULong(), w.pad, w.pointer, pen, hasTransfer(sync), diskHeld))
            if (action is WatchAction.Close) {
                cause = if (action.reason == WatchClose.UNPROVEN) "network changed, no answer" else "watchdog"
                closeReason = "The Mac stopped answering."
                closeSocket()
            }
        }
    }

    /** A note is on its way in either direction: the link has something to lose. */
    private fun hasTransfer(sync: SyncEngine?): Boolean = currentScheduler?.file != null || sync?.transferring == true || sync?.receiver?.receiving == true
}

/** One trackpad packet a Bluetooth connection interval (11.25 to 15 ms). */
private const val BLUETOOTH_POINTER_GAP_NS = 11_000_000L

/** At a stop, how long the stream's queue may take to go out before `pad` off is written. */
private const val STOP_FLUSH_MS = 200L

/** What the link asks of the socket so a pen frame never queues behind much of a note copy (remaining-v1 L.5). */
object LinkTuning {
    /**
     * TCP_NOTSENT_LOWAT, set on Android: a write waits while the kernel holds this much unsent, so a note copy keeps at most
     * about this much queued ahead of the next pen frame, however large the send buffer. Bytes in flight are not limited.
     */
    const val NOTSENT_LOWAT = 16 * 1024
    /** The most the kernel then holds unsent ahead of a new write: the mark, plus one chunk written just under it. */
    val UNSENT_BYTES = NOTSENT_LOWAT + SendScheduler.CHUNK_BYTES + Wire.FILE_HEADER
}
