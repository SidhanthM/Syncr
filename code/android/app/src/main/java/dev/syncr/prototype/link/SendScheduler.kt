package dev.syncr.prototype.link

import dev.syncr.core.InkSend
import dev.syncr.core.LinkMessage
import java.io.File
import java.io.RandomAccessFile
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.Executor

/** Link thread: the next message of a file transfer, in order: chunks, then `file_end`. */
interface FileSource {
    /** The next whole message, unframed, or null when the transfer has nothing more to send. */
    fun next(): ByteArray?
    val finished: Boolean
    /** Chunks not yet written (the `file_end` not counted); 0 when unknown. */
    val remaining: Long get() = 0
    /** Small enough to go while the pen is writing (a few typed words), behind the live frames that queue ahead of it. */
    val small: Boolean get() = false
    fun close()
}

/**
 * Reads [file] in chunks of [chunkBytes], one per [next], then yields the `file_end` control message. With [files], every
 * chunk is read ahead on that thread so the link thread never waits for the disk (remaining-v1 L.5): [next] returns null
 * until the next chunk is ready, and [wake] runs when it is. A read that fails is thrown from [next], as without [files].
 */
class FileStream(
    private val file: File,
    private val xfer: Long,
    val chunks: Long,
    private val disk: BulkDisk = BulkDisk.REAL,
    private val chunkBytes: Int = Wire.FILE_CHUNK_DATA,
    private val files: Executor? = null,
    private val wake: Runnable? = null,
) : FileSource {
    // The reading side: the link thread without [files], else the files thread.
    private var raf: RandomAccessFile? = null
    private val buffer = ByteArray(chunkBytes)
    private var readIndex = 0L

    // The link thread's side.
    private var index = 0L
    private var endSent = false

    private val lock = Any()
    private val ready = ArrayDeque<ByteArray>()
    private var reading = false
    private var failure: java.io.IOException? = null
    @Volatile private var closed = false

    override val finished get() = endSent
    override val remaining get() = maxOf(0, chunks - index)
    override val small get() = chunks <= 1

    override fun next(): ByteArray? {
        if (endSent) return null
        if (index >= chunks) {
            endSent = true
            close()
            return LinkMessage.FileEnd(xfer).encode()
        }
        if (files == null) return read().also { index++ }
        synchronized(lock) {
            failure?.let { throw it }
            val message = ready.removeFirstOrNull()
            if (message != null) index++
            readAhead()
            return message
        }
    }

    /** Under [lock]: starts reading the next chunk unless one is being read or enough are ready. */
    private fun readAhead() {
        if (reading || closed || failure != null || readIndex >= chunks || ready.size >= AHEAD) return
        reading = true
        files!!.execute {
            val message = try { if (closed) null else read() } catch (e: java.io.IOException) { synchronized(lock) { failure = e }; null }
            synchronized(lock) {
                reading = false
                if (message != null && !closed) { ready.addLast(message); readAhead() }
            }
            wake?.run()
        }
    }

    private fun read(): ByteArray {
        val r = raf ?: RandomAccessFile(file, "r").also { raf = it }
        var n = 0
        while (n < buffer.size) {
            val got = disk.read(r, buffer, n, buffer.size - n)
            if (got < 0) break
            n += got
        }
        if (n == 0) throw java.io.IOException("transfer file shorter than offered")
        return Wire.fileChunk(xfer, readIndex++, buffer, n)
    }

    override fun close() {
        closed = true
        val shut = Runnable { raf?.close(); raf = null }
        // After any read in flight on the files thread, never under it.
        if (files != null) try { files.execute(shut) } catch (_: java.util.concurrent.RejectedExecutionException) { } else shut.run()
    }

    private companion object {
        /** Chunks read ahead: one on the wire while the next waits. */
        const val AHEAD = 2
    }
}

/**
 * One message for the socket, as [SendScheduler.poll] hands it out (one instance, reused; link thread only). A live ink message
 * ([framed]) comes from the core ready to write: its 4-byte length is already in front, and the second path's datagram, when there is
 * one, follows it in the same array. Any other message is unframed: the writer adds the length.
 */
class Outgoing internal constructor() {
    var bytes: ByteArray = ByteArray(0)
        private set
    /** The stream message's bytes at the start of [bytes] (with the length in front when [framed]). */
    var streamLen = 0
        private set
    var framed = false
        private set
    /** The datagram's bytes right after the stream message; 0 for none. */
    var datagramLen = 0
        private set
    /** The Bluetooth payload's bytes right after the datagram; 0 for none (Bluetooth ink v1). */
    var bluetoothLen = 0
        private set
    /** A live ink frame's body kind (1 Begin, 2 Samples, 3 End, 4 Cancel, 5 Hover); 0 for a durable chunk or any other message. */
    var body = 0
        private set
    /** Live ink still queued behind this message (live ink only). */
    var queuedPreview = 0L
        private set
    /** A live ink frame's number from welcome (the Mac counts it by the same); -1 for none. */
    var number = -1
        private set
    /** Written only once the writer has nothing ahead of it ([StreamWriter.Item.alone]): a file chunk or a trackpad packet. */
    var alone = false
        private set
    /** Encodes the message again at its write: a pong says when it was written, not when it was queued. */
    var restamp: (() -> ByteArray)? = null
        private set

    internal fun message(message: ByteArray, alone: Boolean = false, restamp: (() -> ByteArray)? = null): Outgoing {
        bytes = message; streamLen = message.size; framed = false; datagramLen = 0; bluetoothLen = 0; body = 0; queuedPreview = 0; number = -1
        this.alone = alone; this.restamp = restamp
        return this
    }

    internal fun ink(send: InkSend): Outgoing {
        bytes = send.bytes; streamLen = send.streamLen.toInt(); framed = true; datagramLen = send.datagramLen.toInt()
        bluetoothLen = send.bluetoothLen.toInt()
        body = send.body.toInt(); queuedPreview = send.queuedPreview.toLong(); number = send.number?.toInt() ?: -1
        alone = false; restamp = null
        return this
    }
}

/**
 * Link thread: picks the next message to write, by wifi-link-v0 §2's priority. Control first, then preview and
 * stroke-commit frames (pumped from the pen's ring into the core's send queue, then popped), then file chunks. Called
 * once per write, so a preview that arrives while a chunk is being written waits for that one chunk and no more.
 * No chunk of a large file is started while the pen is writing or hovering ([FeedPump.penActive]) or pointer motion went out
 * within [INPUT_GRACE_NS]: the link loop looks again shortly. A small file (one chunk, a delta of typed words) goes at once,
 * still behind every control and live frame.
 */
class SendScheduler(private val out: PreviewOut, private val pump: FeedPump, private val clock: Clock = Clock.SYSTEM) {
    /** A control message, or a trackpad packet ([pointer]) with the time the app handed it over ([atMs], [atNs] on [clock]). */
    private class Pending(val command: LinkMessage?, val pointer: PointerInput? = null, val atMs: Long = 0, val atNs: Long = 0)
    private val control = ConcurrentLinkedQueue<Pending>()
    /** Trackpad packets in [control]. Only a bound for the queue rule: briefly behind the queue while the two threads race. */
    private val pointersWaiting = java.util.concurrent.atomic.AtomicInteger()

    /** The transfer in flight, if any; set by the sync sender after its `file` message is queued. */
    @Volatile var file: FileSource? = null

    @Volatile var wake: Runnable? = null

    /** Link thread: what a trackpad packet needs from the session when it is written. Null: every packet is dropped. */
    var pointerGate: PointerGate? = null

    /** One line when the queue rule stops pointer mode. */
    var log: (String) -> Unit = {}

    /**
     * Whether the stream writer has room in a lane (improve-v1 P3): asked before a message is taken from where it waits, so nothing is
     * taken that cannot be handed over at once. The connection sets its writer's; alone (tests) every lane has room.
     */
    internal var room: (StreamWriter.Lane) -> Boolean = { true }

    /** When the last pointer packet was written ([Clock.nowNs]); 0 for never. */
    @Volatile private var pointerAt = 0L

    /**
     * Bluetooth only: at least this long between two trackpad packets. The radio carries about one a connection interval; more would queue in
     * the phone's stack and arrive late, while what waits here is merged. 0: none.
     */
    var pointerGapNs = 0L
    private var pointerSentNs = 0L
    /** After a [poll] that held a trackpad packet back for the gap: how long until it may go. 0 otherwise. */
    var holdNs = 0L
        private set

    /** The buttons of the last packet written: what the Mac holds down now. 0 again at every change of pointer mode. */
    @Volatile private var lastPointerButtons = 0

    /** True while pointer motion is flowing: a large transfer's next chunk waits, as it does for the pen. */
    fun pointerActive(now: Long = clock.nowNs()) = pointerAt != 0L && now - pointerAt < INPUT_GRACE_NS

    fun sendControl(c: LinkMessage) {
        if (c is LinkMessage.PointerMode) {
            if (!c.on) dropPointers()
            lastPointerButtons = 0
        }
        control.add(Pending(c))
        wake?.run()
    }

    /**
     * Any thread (the trackpad's UI thread): queues one packet, stamped now. This is its only queue; the link thread judges it once,
     * when it reaches the head ([poll]): waited longer than [POINTER_MAX_AGE_NS], or more than [POINTER_QUEUE_MAX] waiting, and every
     * waiting packet is dropped and `pointermode` off goes in its place, as one message among the others (nothing overtakes it).
     */
    fun queuePointer(input: PointerInput) {
        pointerAt = clock.nowNs()
        pointersWaiting.incrementAndGet() // before the add, so a packet is never taken off a count it is not in yet
        control.add(Pending(null, input, clock.nowMs(), clock.nowNs()))
        wake?.run()
    }

    private fun dropPointers(): Int {
        var dropped = 0
        // `remove` says whether this call took the entry: `removeIf` would also count one the link thread took meanwhile.
        for (e in control) if (e.pointer != null && control.remove(e)) dropped++
        pointersWaiting.addAndGet(-dropped)
        return dropped
    }

    /**
     * The control message [poll] last returned, as the typed message it was encoded from: null when that message was another
     * kind, or a `file_end` made by a transfer. Link thread only, read right after [poll]; it saves parsing what was just written.
     */
    var lastControl: LinkMessage? = null
        private set

    private val outgoing = Outgoing()

    /**
     * The next message, or null when there is nothing to send or the writer has no room for what is next. The returned holder is
     * reused by the next call. A message is taken only when its lane has room ([room]), so the link thread never waits on the stream:
     * a control message that has to wait holds back everything behind it, a trackpad packet is judged when nothing is ahead of it on
     * the stream, a preview frame (numbered as the core hands it out) is taken only when it can be handed over, and a file chunk only
     * when the writer is idle.
     */
    fun poll(): Outgoing? {
        lastControl = null
        holdNs = 0
        while (true) {
            val peeked = control.peek() ?: break
            if (peeked.pointer != null && pointerGapNs > 0) {
                holdNs = (pointerSentNs + pointerGapNs - clock.nowNs()).coerceAtLeast(0)
                if (holdNs > 0) { pump.pump(); return null }
            }
            // Nothing behind a message that waits overtakes it. The pen's ring is still drained into the core, where frames have no number yet.
            if (!room(if (peeked.pointer == null) StreamWriter.Lane.CONTROL else StreamWriter.Lane.ALONE)) { pump.pump(); return null }
            val head = control.poll() ?: break
            val input = head.pointer
            if (input == null) {
                // A pong says when it is written, not when it was queued: a wait in this queue is not part of the Mac's clock offset.
                val command = head.command!!
                val c = if (command is LinkMessage.Pong && command.nowUs != null) restamp(command) else command
                lastControl = c
                return outgoing.message(c.encode(), restamp = if (c is LinkMessage.Pong && c.nowUs != null) ({ restamp(c).encode() }) else null)
            }
            pointerPacket(head, input)?.let { lastControl = it; pointerSentNs = clock.nowNs(); return outgoing.message(PointerWire.encode(it), alone = true) }
            if (lastControl != null) return outgoing.message(lastControl!!.encode()) // the queue rule's `pointermode` off
        }
        pump.pump()
        val preview = room(StreamWriter.Lane.PREVIEW)
        if (preview && room(StreamWriter.Lane.DURABLE)) out.pop()?.let { return outgoing.ink(it) }
        else {
            // The core hands preview out before durable chunks, so with preview queued the pop is a preview frame. Either way the writer
            // holds something, so no file chunk could go alone now.
            if (preview && out.queuedPreviewBytes() > 0) out.pop()?.let { return outgoing.ink(it) }
            return null
        }
        val f = file ?: return null
        if ((pump.penActive() || pointerActive()) && !f.small) return null
        if (!room(StreamWriter.Lane.ALONE)) return null // the chunk stays unread: it is judged again when the writer is free
        val message = f.next()
        if (f.finished) file = null
        return message?.let { outgoing.message(it, alone = true) }
    }

    private fun restamp(p: LinkMessage.Pong): LinkMessage.Pong {
        val ns = clock.nowNs()
        return p.copy(now = ns / 1_000_000, nowUs = ns / 1_000)
    }

    /**
     * Link thread, [head] just taken from the queue: the packet to write, or null. Null with [lastControl] set: the queue rule fired
     * (every waiting packet dropped, `pointermode` off is to be written). Null alone: the session does not want pointer input now.
     * Packets that waited behind [head] are merged into it while each holds the same buttons with no click and no scroll end, so a
     * slow write sends the motion as one packet; a click, a button change or a scroll end is never merged or moved. A packet that
     * changes the buttons goes alone: the Mac presses or lifts where that packet puts the pointer, not where a later one would.
     * A trackpad packet is written here, not by the core: a crossing per packet adds work to a live path.
     */
    private fun pointerPacket(head: Pending, input: PointerInput): LinkMessage.Pointer? {
        val waiting = pointersWaiting.getAndDecrement()
        if (clock.nowNs() - head.atNs > POINTER_MAX_AGE_NS || waiting > POINTER_QUEUE_MAX) {
            val dropped = 1 + dropPointers()
            val gate = pointerGate
            log("pointer queue ${if (waiting > POINTER_QUEUE_MAX) "over $POINTER_QUEUE_MAX packets" else "older than ${POINTER_MAX_AGE_NS / 1_000_000} ms"}: $dropped dropped, pointer mode off")
            if (gate != null && gate.pointerExpired()) lastControl = LinkMessage.PointerMode(1, false)
            lastPointerButtons = 0
            return null
        }
        var merged = input
        var atMs = head.atMs
        while (input.buttons == lastPointerButtons && mergeable(merged)) {
            val next = control.peek()?.pointer ?: break
            val sum = merge(merged, next) ?: break
            atMs = control.poll()!!.atMs
            pointersWaiting.decrementAndGet()
            merged = sum
        }
        val gate = pointerGate ?: return null
        val seq = gate.nextPointerSeq()
        if (seq <= 0) return null
        lastPointerButtons = merged.buttons
        return LinkMessage.Pointer(seq, merged.dx, merged.dy, merged.sx, merged.sy, merged.buttons, merged.click, merged.scrollEnd, atMs, merged.ax, merged.ay)
    }

    /** Entry by entry, so the pointer count comes back to zero with the queue, even while the trackpad is still adding. */
    fun clearControl() {
        lastPointerButtons = 0
        while (true) {
            val head = control.poll() ?: return
            if (head.pointer != null) pointersWaiting.decrementAndGet()
        }
    }

    /** For the disconnect line: control messages waiting, and the chunks of the file in flight not yet written. */
    fun queuedControl(): Int = control.size
    fun queuedFileChunks(): Long = file?.remaining ?: 0

    companion object {
        /** Bytes of a note in each chunk this phone sends: at 20 Mbit/s one takes 6.5 ms, the most a pen frame waits behind it. */
        val CHUNK_BYTES = LINK_TIMINGS.phoneSmallTransferBytes.toInt()
        val INPUT_GRACE_NS = LINK_TIMINGS.phoneHoldMs.toLong() * 1_000_000L
        /** The trackpad queue's one rule (the core's `link_timings()`): a packet older than this, or more than this many waiting. */
        val POINTER_MAX_AGE_NS = LINK_TIMINGS.pointerMaxAgeMs.toLong() * 1_000_000L
        val POINTER_QUEUE_MAX = LINK_TIMINGS.pointerQueueMax.toInt()

        private fun mergeable(p: PointerInput) = p.click == 0 && !p.scrollEnd

        /**
         * [a] and then [b] as one packet, or null when they may not be one: a click, a scroll end, other buttons, a sum past the bound,
         * or cursor motion with scroll (the Mac ends a scroll before it moves the cursor, so the two summed would run in another order).
         * The pen's packets are places, not motion: two with the same button are the later one, and one never merges with a finger's.
         */
        internal fun merge(a: PointerInput, b: PointerInput): PointerInput? {
            if (!mergeable(a) || !mergeable(b) || a.buttons != b.buttons || a.pen != b.pen) return null
            if (a.pen) return b
            val moves = a.dx != 0.0 || a.dy != 0.0 || b.dx != 0.0 || b.dy != 0.0
            if (moves && (a.sx != 0.0 || a.sy != 0.0 || b.sx != 0.0 || b.sy != 0.0)) return null
            val sum = PointerInput(a.dx + b.dx, a.dy + b.dy, a.sx + b.sx, a.sy + b.sy, a.buttons)
            return if (sum.valid()) sum else null
        }
    }
}

/** Link thread: what the session decides for trackpad packets as the scheduler writes them. */
interface PointerGate {
    /** The `seq` for the next packet, or 0 when pointer input is not wanted or not approved now (the packet is dropped). */
    fun nextPointerSeq(): Long
    /** The queue rule fired and every waiting packet is gone: pointer mode ends here. True when `pointermode` off is to be sent. */
    fun pointerExpired(): Boolean
}
