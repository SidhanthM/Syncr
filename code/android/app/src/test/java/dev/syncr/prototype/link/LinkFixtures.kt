package dev.syncr.prototype.link

import dev.syncr.core.GoneNote
import dev.syncr.core.PeerDelete
import dev.syncr.core.InkSend
import dev.syncr.core.FileOffer
import dev.syncr.core.InkStroke
import dev.syncr.core.LinkMessage
import dev.syncr.core.PadToolMessage
import dev.syncr.core.PreviewBody
import dev.syncr.core.PreviewFrame
import dev.syncr.core.SampleChannels
import dev.syncr.core.StrokeCommit
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.file.Files
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import org.json.JSONArray
import org.json.JSONObject

/**
 * A clock the test moves. Under a session driven by hand, setting [now] is all there is to it. A real [LinkClient]'s threads still
 * park on real time (the link thread 100 ms at most while it waits to reconnect, the watch for a pass) and read this clock when they
 * wake, so a test moves it with [advance]: in steps the watch does not take for a stall of the whole app, each one seen by the
 * thread named before the next. What the link does about the new time has then begun, with no sleep in the test.
 */
class FakeClock(@Volatile var now: Long = 1_000) : Clock {
    private class Seen(val at: Long, val times: Int)
    private val reads = ConcurrentHashMap<String, Seen>()

    override fun nowMs(): Long {
        val t = now
        reads.compute(Thread.currentThread().name) { _, s -> Seen(t, if (s?.at == t) s.times + 1 else 1) }
        return t
    }

    /** Waits until [thread] has read the time as it is now [times] times: at the second read, what it did on the first is done. */
    fun awaitSeen(thread: String, times: Int = 1) =
        check(poll(5_000, every = 2) { reads[thread].let { it != null && it.at == now && it.times >= times } }) { "$thread did not read the clock at $now" }

    /** Moves the time [ms] on, [step] at a time, each step seen by [thread]. */
    fun advance(ms: Long, thread: String, step: Long = 500) {
        var left = ms
        while (left > 0) {
            val d = minOf(step, left)
            now += d; left -= d
            awaitSeen(thread)
        }
    }

    /** Like [advance], for what ends [thread]'s reading (the watch has none once it closes the connection): true once [done] holds. */
    fun advanceUntil(maxMs: Long, thread: String, step: Long = 500, done: () -> Boolean): Boolean {
        var moved = 0L
        while (!done() && moved < maxMs) {
            now += step; moved += step
            poll(5_000, every = 2) { done() || reads[thread]?.at == now }
        }
        return poll(1_000, every = 2, until = done)
    }

    /** Waits until [thread] stops reading the clock for a while: for the reader, until it is held and takes nothing more in. */
    fun awaitQuiet(thread: String) {
        var last = reads[thread]
        check(poll(10_000, every = 200) { val s = reads[thread]; (s != null && s === last).also { last = s } }) { "$thread never went quiet" }
    }

    companion object {
        /** The names [LinkClient] gives the threads that read its clock. */
        const val LINK = "syncr-link"
        const val WATCH = "syncr-link-watchdog"
        const val READER = "syncr-link-reader"
    }
}

/** Waits for the link thread to finish what it had been given and go round its loop once more (the shown status is brought up to date there). */
fun LinkClient.settle() = repeat(2) {
    val done = CountDownLatch(1)
    post { done.countDown() }
    check(done.await(5, TimeUnit.SECONDS)) { "the link thread did not run a posted task" }
}

class MemoryStore(private val id: String = "0123456789abcdef0123456789abcdef", var current: Pairing? = null) : PairingStore {
    var forgets = 0
    override fun phoneId() = id
    override fun pairing() = current
    override fun save(pairing: Pairing) { current = pairing }
    override fun forget() { current = null; macPaper = null; forgets++ }
    var macPaper: Boolean? = null
    override fun paper() = macPaper
    override fun savePaper(dark: Boolean) { macPaper = dark }
}

/** Posted tasks wait for [runPosted]; background work runs at once, so a test controls only the return to the link thread. */
class FakeLoop : LinkLoop {
    private val posted = ArrayDeque<Runnable>()
    override fun post(task: Runnable) { posted += task }
    override fun background(task: Runnable) = task.run()
    fun runPosted() { while (posted.isNotEmpty()) posted.removeFirst().run() }
}

/**
 * A stand-in for the core's live ink queue: previews pop before durable chunks, like the real one. Each frame is recorded as the
 * [PreviewFrame] it is (a batch read back from its packed bytes) and pops as three bytes (kind, version, body kind) behind a length.
 * A collected batch goes to the real core stroke, so commits are the core's own.
 */
class FakeOut : PreviewOut {
    val frames = ArrayList<PreviewFrame>()
    val commits = ArrayList<StrokeCommit>()
    private val previews = ArrayDeque<ByteArray>()
    private val durable = ArrayDeque<ByteArray>()
    var refuseCommits = 0
    var welcomes = 0
    var key: Long? = null

    private fun record(epoch: Long, noteId: String, sheetId: String, strokeId: String?, sequence: Long, sentMs: Long, body: PreviewBody): Boolean {
        frames += PreviewFrame(epoch.toUInt(), noteId, sheetId, strokeId, sequence.toUInt(), sentMs.toULong(), body)
        val kind = when (body) {
            is PreviewBody.Begin -> 1
            is PreviewBody.Samples -> 2
            is PreviewBody.End -> 3
            PreviewBody.Cancel -> 4
            is PreviewBody.Hover -> 5
        }
        previews += byteArrayOf(Wire.KIND_PREVIEW.toByte(), 1, kind.toByte())
        return true
    }

    private fun record(stroke: InkStroke, sequence: Long, sentMs: Long, body: PreviewBody) =
        record(stroke.epoch().toLong(), stroke.noteId(), stroke.sheetId(), stroke.strokeId(), sequence, sentMs, body)

    override fun begin(stroke: InkStroke, sequence: Long, sentMs: Long) =
        record(stroke, sequence, sentMs, PreviewBody.Begin(stroke.brush()))

    override fun samples(stroke: InkStroke, batch: ByteArray, sequence: Long, sentMs: Long, preview: Boolean, collect: Boolean): Boolean {
        if (collect) stroke.collect(batch)
        if (!preview) return false
        return record(stroke, sequence, sentMs, PreviewBody.Samples(batchFirst(batch).toUInt(), unpack(batch)))
    }

    override fun end(stroke: InkStroke, sequence: Long, total: Int, sentMs: Long) = record(stroke, sequence, sentMs, PreviewBody.End(total.toUInt()))
    override fun cancel(stroke: InkStroke, sequence: Long, sentMs: Long) = record(stroke, sequence, sentMs, PreviewBody.Cancel)
    override fun hover(epoch: Long, noteId: String, sheetId: String, sequence: Long, x: Float, y: Float, sentMs: Long) =
        record(epoch, noteId, sheetId, null, sequence, sentMs, PreviewBody.Hover(x, y))

    override fun commit(commit: StrokeCommit) {
        if (refuseCommits > 0) { refuseCommits--; throw dev.syncr.core.CoreException.ResourceLimit("backlog", true) }
        commits += commit
        durable += byteArrayOf(Wire.KIND_STROKE.toByte(), 1, 1)
    }

    override fun pop(): InkSend? {
        previews.removeFirstOrNull()?.let { return ink(it, it[2].toUByte(), previews.size.toLong() * 3) }
        return durable.removeFirstOrNull()?.let { ink(it, 0u, 0) }
    }

    override fun queuedPreviewBytes() = previews.size.toLong() * 3

    /** One durable chunk queued, as a commit's would be. */
    fun durableChunk() { durable += byteArrayOf(Wire.KIND_STROKE.toByte(), 1, 1) }
    override fun welcomed() { welcomes++ }
    override fun secondPath(key: Long) { this.key = key }
    override fun reset() { previews.clear(); durable.clear(); key = null }
}

/** [message] as the core hands live ink out: its length in front, no datagram. */
fun ink(message: ByteArray, body: UByte, queued: Long) =
    InkSend(Wire.frame(message), (message.size + 4).toUInt(), 0u, body, queued.toULong(), null)

/** The first index of a packed batch. */
fun batchFirst(batch: ByteArray): Int = java.nio.ByteBuffer.wrap(batch).order(java.nio.ByteOrder.LITTLE_ENDIAN).getInt(0)

/** A packed batch read back as channels (the inverse of [BatchPacker.pack]). */
fun unpack(batch: ByteArray): SampleChannels {
    val b = java.nio.ByteBuffer.wrap(batch).order(java.nio.ByteOrder.LITTLE_ENDIAN)
    val n = b.getShort(4).toInt() and 0xffff
    val mask = batch[6].toInt()
    b.position(7)
    fun floats() = List(n) { b.float }
    val x = floats(); val y = floats(); val p = floats()
    val e = List(n) { b.int.toUInt() }
    val tilt = if (mask and 1 != 0) floats() else null
    val orientation = if (mask and 2 != 0) floats() else null
    return SampleChannels(x, y, p, e, tilt, orientation)
}

/** The message the scheduler hands out, without its length (tests read messages the way the other end does). */
fun Outgoing.message(): ByteArray = if (framed) bytes.copyOfRange(4, streamLen) else bytes.copyOf(streamLen)

/** The next message, unframed: what the tests read. */
fun SendScheduler.next(): ByteArray? = poll()?.message()

val MAC_ID = "fedcba9876543210fedcba9876543210"

/** A JSON object as plain maps and lists, whole numbers as [Long] and the rest as [Double]: what the tests compare with. */
fun plainJson(text: String): Map<String, Any?> {
    fun plain(v: Any?): Any? = when (v) {
        is JSONObject -> v.keys().asSequence().associateWith { plain(v.get(it)) }
        is JSONArray -> (0 until v.length()).map { plain(v.get(it)) }
        JSONObject.NULL -> null
        is Int -> v.toLong()
        is java.math.BigDecimal -> v.toDouble()
        else -> v
    }
    @Suppress("UNCHECKED_CAST")
    return plain(JSONObject(text)) as Map<String, Any?>
}

/** SHA-256 in hex, as a `file` offer carries it. */
fun sha256Hex(bytes: ByteArray): String = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

/** Everything one [SessionHarness.collect] took from the send queue, as the Mac would read it. */
class Sent {
    val controls = ArrayList<LinkMessage>()
    /** The last `file` offered, its chunks in order, the bytes in them, and whether a `file_end` came. */
    var file: FileOffer? = null
    val chunks = ArrayList<Wire.FileChunk>()
    val bytes = ByteArrayOutputStream()
    var ended = false
    /** Bytes on the wire, each message with its length in front. */
    var wire = 0L
}

class NotesFixture : NoteSource {
    val notes = ArrayList<NoteMeta>()
    val contents = HashMap<String, ByteArray>()
    var exportSeq = HashMap<String, Long>()
    /** Delta sync: what [heads] answers, what [exportDelta] writes (a note absent here has no delta), and what [applyDelta] says. */
    val headsOf = HashMap<String, Map<String, String>>()
    val deltas = HashMap<String, ByteArray>()
    /** Notes whose new operations carry older IDs than the newest known one: the heads do not show them. */
    val behind = HashSet<String>()
    val exportedDeltas = ArrayList<Pair<String, Map<String, String>>>()
    var deltaOutcome: CopyOutcome = CopyOutcome.Applied(1, NoteDigest("0".repeat(64), 1), "delta")
    val deltasApplied = ArrayList<Pair<String, Long>>()
    /** What [digests] answers: the operation set of each note. */
    val digestsOf = HashMap<String, NoteDigest>()
    val copiesApplied = ArrayList<String>()
    /** Whether the editor is mid-store for a note (typing); tests set it. */
    var editingNow: (String) -> Boolean = { false }
    override fun editing(id: String) = editingNow(id)
    /** Deletes made here, what each of the Mac's comes to, and the kept notes whose record can be taken back. */
    var madeHere: List<GoneNote> = emptyList()
    var deleteOutcome: (GoneNote) -> PeerDelete = { PeerDelete.REMOVED }
    val canTakeBack = HashSet<String>()
    override fun deletes() = madeHere
    override fun applyDelete(delete: GoneNote) = deleteOutcome(delete)
    override fun takeBack(id: String) = id in canTakeBack
    override fun list() = notes.toList()
    override fun heads(id: String) = headsOf[id]
    override fun digests(ids: List<String>): Map<String, NoteDigest> = ids.mapNotNull { id -> digestsOf[id]?.let { id to it } }.toMap()
    override fun exportDelta(id: String, base: Map<String, String>, dest: File): DeltaExport? {
        exportedDeltas += id to base
        val bytes = deltas[id] ?: return null
        dest.writeBytes(bytes)
        return DeltaExport(notes.first { it.id == id }.seq, if (headsOf[id] == base && id !in behind) 0 else 1)
    }
    override fun applyDelta(id: String, file: File): CopyOutcome { deltasApplied += id to file.length(); return deltaOutcome }
    override fun applyCopy(id: String, file: File): CopyOutcome { copiesApplied += id; return CopyOutcome.Applied(1, NoteDigest("1".repeat(64), 2), "merged") }
    override fun exportCopy(id: String, dest: File): Long? {
        val bytes = contents[id] ?: return null
        dest.writeBytes(bytes)
        return exportSeq[id] ?: notes.first { it.id == id }.seq
    }
}

/** A pairing with the test Mac: a session starts with it unless a test is about pairing, as `welcome` is refused without one. */
val PAIRED get() = Pairing(MAC_ID, "Test Mac", "cd".repeat(32))

/** A session wired to fakes, driven by hand. */
class SessionHarness(
    val store: MemoryStore = MemoryStore(current = PAIRED),
    private val endpoint: Endpoint = Endpoint("127.0.0.1", 1, "Test Mac", MAC_ID),
) {
    val clock = FakeClock()
    val out = FakeOut()
    val feed = PenFeed(clock)
    val pump = FeedPump(feed, out, clock)
    val scheduler = SendScheduler(out, pump, clock)
    val loop = FakeLoop()
    val source = NotesFixture()
    val temp: File = Files.createTempDirectory("syncr-link-test-").toFile()
    internal val sync = SyncEngine(source, scheduler, loop, clock, temp)
    val latency = LatencyLog { }
    val statuses = ArrayList<SessionStatus>()
    val targets = ArrayList<StreamTarget>()
    var closed: Pair<String, Boolean>? = null
    val toolsReceived = ArrayList<PadToolMessage>()
    val logs = ArrayList<String>()
    val pointerStatuses = ArrayList<PointerStatus>()
    val datagramOffers = ArrayList<LinkEvent.Datagrams>()
    val gone = ArrayList<Set<String>>()
    /** What the app wants: changes reach the session at once, as the client's inbox would hand them over. */
    val wishes = LinkWishes()
    private fun connection() = LinkSession("Test phone", store, endpoint, scheduler, sync, pump, feed, clock, latency, source, ::event, wishes = wishes)
    var session = connection()
        private set

    /** A new connection for the same phone, as the client makes one after a drop: started, its hello already taken. */
    fun reconnect() { session = connection(); session.start(); drain() }

    init { wishes.changed = Runnable { session.wishesChanged() } }

    /** One watchdog pass at the fake clock's time, with a byte just in (the link is alive) and nothing open. */
    fun watchPass() = session.watchPass(dev.syncr.core.WatchPass(clock.now.toULong(), clock.now.toULong(), 0UL, false, false, false, false, false))

    /** The session's event stream, recorded in the fields the tests read. */
    private fun event(event: LinkEvent) {
        when (event) {
            is LinkEvent.Status -> statuses += event.status
            is LinkEvent.Target -> targets += event.target
            is LinkEvent.Close -> closed = event.reason to event.fatal
            is LinkEvent.Tool -> toolsReceived += event.tool
            is LinkEvent.Log -> logs += event.line
            is LinkEvent.Pointer -> pointerStatuses += event.status
            is LinkEvent.Datagrams -> datagramOffers += event
            is LinkEvent.Gone -> gone += event.ids
            is LinkEvent.Bluetooth, is LinkEvent.Connected, is LinkEvent.Wanted, is LinkEvent.Delivered, is LinkEvent.Layout, is LinkEvent.Selection, LinkEvent.Paper -> Unit
        }
    }

    /** Everything queued to send, control messages parsed; other kinds are returned raw. */
    fun drain(): List<Any> {
        val list = ArrayList<Any>()
        while (true) {
            val m = scheduler.next() ?: break
            list += if (Wire.kind(m) == Wire.KIND_CONTROL) Messages.parse(m)!! else m
        }
        return list
    }

    fun controls() = drain().filterIsInstance<LinkMessage>()

    /** Everything queued to send, with a file transfer put back together. */
    fun collect(): Sent {
        val s = Sent()
        while (true) {
            val m = scheduler.next() ?: break
            s.wire += m.size + 4
            when (Wire.kind(m)) {
                Wire.KIND_CONTROL -> Messages.parse(m)!!.also { c ->
                    s.controls += c
                    if (c is LinkMessage.File) s.file = c.offer
                    if (c is LinkMessage.FileEnd) s.ended = true
                }
                Wire.KIND_FILE -> Wire.parseFileChunk(m).also { s.chunks += it; s.bytes.write(it.data) }
            }
        }
        return s
    }

    fun mac(c: LinkMessage) = session.onControl(c)

    fun welcome(epoch: Long = 7) = mac(LinkMessage.Welcome(Messages.limits.version, "Test Mac", MAC_ID, epoch))

    fun cleanup() { temp.deleteRecursively() }
}
