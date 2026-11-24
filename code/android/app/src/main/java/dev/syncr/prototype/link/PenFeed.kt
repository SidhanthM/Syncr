package dev.syncr.prototype.link

import dev.syncr.core.Brush
import dev.syncr.core.CoordinateSpace
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.atomic.AtomicInteger

/**
 * Samples of a stroke that will be committed and found the ring full (deepen-link S.2.2). Written by the pen thread only on the
 * overflow path, then handed to the link thread once, with the End slot or through [PenFeed.takeOrphans]. Only this path allocates.
 * Real samples only, in order: once a stroke spills it keeps spilling to its end.
 */
class Spill internal constructor(
    val noteId: String, val sheetId: String, val strokeId: String, val brush: Brush, val space: CoordinateSpace, val revision: Long,
    val hasTilt: Boolean, val hasOrientation: Boolean,
    /** False when no slot was free for the stroke's Begin either: the whole stroke is here. */
    val beganInRing: Boolean,
    /** The index of the first sample here. */
    val firstIndex: Int,
) {
    var count = 0
        private set
    /** The stroke's sample count at pen-up (ring and spill together); set by the pen thread before the hand-over. */
    var total = 0
        internal set
    /** The stroke passed [PenFeed.MAX_SPILL]: nothing more was kept and it is to be cancelled. */
    var overflowed = false
        private set
    var x = FloatArray(INITIAL); private set
    var y = FloatArray(INITIAL); private set
    var pressure = FloatArray(INITIAL); private set
    var tilt = FloatArray(INITIAL); private set
    var orientation = FloatArray(INITIAL); private set
    var elapsedMs = IntArray(INITIAL); private set

    internal fun add(px: Float, py: Float, pr: Float, t: Float, o: Float, e: Int) {
        if (count >= PenFeed.MAX_SPILL) { overflowed = true; return }
        if (count == x.size) {
            val n = count * 2
            x = x.copyOf(n); y = y.copyOf(n); pressure = pressure.copyOf(n); tilt = tilt.copyOf(n); orientation = orientation.copyOf(n); elapsedMs = elapsedMs.copyOf(n)
        }
        x[count] = px; y[count] = py; pressure[count] = pr; tilt[count] = t; orientation[count] = o; elapsedMs[count] = e
        count++
    }

    private companion object { const val INITIAL = 256 }
}

/**
 * The pen thread's only contact with the link (wifi-link-v0 §4). A fixed ring of preallocated slots: the pen thread
 * writes a slot, publishes it with one volatile store and wakes the link thread; it never waits, never takes a lock and
 * allocates nothing. When the ring is full, sample batches are dropped and counted, so the receiver sees a sample-index
 * gap and drops that preview cleanly; Begin, End and Cancel have a few reserved slots so a stroke can always finish.
 *
 * One producer (the UI thread, in the note canvas or on the pad) and one consumer (the link thread, via [drain]).
 * Samples are real measured points only, never predicted ones.
 */
class PenFeed(private val clock: Clock = Clock.SYSTEM) {
    enum class Kind { BEGIN, SAMPLES, END, CANCEL, HOVER }

    /** One queued event. Fields are only valid inside [drain]'s callback. */
    class Slot {
        var kind = Kind.SAMPLES
        var noteId = ""
        var sheetId = ""
        var strokeId = ""
        var brush: Brush? = null
        var space = CoordinateSpace.CANVAS
        var revision = 0L
        var commit = false
        var hasTilt = false
        var hasOrientation = false
        var firstIndex = 0
        var count = 0
        var total = 0
        /** Event time (monotonic ns) of the last sample here: what the latency log measures from. */
        var eventNs = 0L
        var hoverX = 0f
        var hoverY = 0f
        /** END only: what the stroke spilled when the ring was full; null when nothing was. */
        var spill: Spill? = null
        val x = FloatArray(MAX_BATCH)
        val y = FloatArray(MAX_BATCH)
        val pressure = FloatArray(MAX_BATCH)
        val elapsedMs = IntArray(MAX_BATCH)
        val tilt = FloatArray(MAX_BATCH)
        val orientation = FloatArray(MAX_BATCH)
    }

    private val slots = Array(CAPACITY + RESERVED) { Slot() }
    private val head = AtomicInteger()
    private val tail = AtomicInteger()
    private val dropped = AtomicInteger()

    /** True while a session is welcomed; the pen side checks it once at pen-down. */
    @Volatile var enabled = false

    /** Wakes the link thread; set once by the client. */
    @Volatile var wake: Runnable? = null

    val droppedBatches: Int get() = dropped.get()

    // Producer state: only the pen thread touches these.
    private var open = false
    private var hasTilt = false
    private var hasOrientation = false
    private var sampleIndex = 0
    private var startMs = Long.MIN_VALUE
    private var current: Slot? = null
    private var commitStroke = false
    private var spill: Spill? = null
    private var bNote = ""
    private var bSheet = ""
    private var bId = ""
    private var bBrush: Brush? = null
    private var bSpace = CoordinateSpace.CANVAS
    private var bRev = 0L

    /** Strokes whose end could not be put in the ring: they finish here, with their spill. */
    private val orphans = ConcurrentLinkedQueue<Spill>()

    /** True when a stroke is open on the pen side. */
    val isOpen: Boolean get() = open

    private fun acquire(reserved: Boolean): Slot? {
        val t = tail.get()
        if (t - head.get() >= if (reserved) slots.size else CAPACITY) return null
        return slots[t % slots.size]
    }

    private fun publish() {
        tail.set(tail.get() + 1)
        wake?.run()
    }

    /** Pen-down. False when the link is not up or no slot was free: this stroke is then not mirrored. */
    fun begin(
        noteId: String, sheetId: String, strokeId: String, brush: Brush, space: CoordinateSpace, revision: Long,
        commit: Boolean, hasTilt: Boolean, hasOrientation: Boolean,
    ): Boolean {
        if (!enabled) return false
        current = null
        spill = null
        val s = acquire(reserved = true)
        if (s == null) {
            // No slot even for Begin. A stroke that will be committed still has to be kept: it lives in the spill alone.
            if (!commit) return false
            spill = Spill(noteId, sheetId, strokeId, brush, space, revision, hasTilt, hasOrientation, beganInRing = false, firstIndex = 0)
            open = true
            commitStroke = true
            this.hasTilt = hasTilt; this.hasOrientation = hasOrientation
            sampleIndex = 0
            startMs = Long.MIN_VALUE
            return true
        }
        s.kind = Kind.BEGIN
        s.noteId = noteId; s.sheetId = sheetId; s.strokeId = strokeId
        s.brush = brush; s.space = space; s.revision = revision
        s.commit = commit; s.hasTilt = hasTilt; s.hasOrientation = hasOrientation
        open = true
        commitStroke = commit
        bNote = noteId; bSheet = sheetId; bId = strokeId; bBrush = brush; bSpace = space; bRev = revision
        this.hasTilt = hasTilt; this.hasOrientation = hasOrientation
        sampleIndex = 0
        startMs = Long.MIN_VALUE
        publish()
        return true
    }

    /**
     * Adds one measured sample ([timeMs] is the event time, monotonic ms; [timeNs] the same instant in ns, which the latency log
     * reads: a caller without a finer stamp leaves it). Units are the stroke's coordinate space.
     */
    fun sample(x: Float, y: Float, pressure: Float, tilt: Float, orientation: Float, timeMs: Long, timeNs: Long = timeMs * 1_000_000L) {
        if (!open) return
        if (startMs == Long.MIN_VALUE) startMs = timeMs
        val sp = spill
        if (sp != null) {
            // Spilling: the rest of the stroke goes here, so the order holds.
            sp.add(x, y, pressure, tilt, orientation, elapsedSince(timeMs))
            sampleIndex++
            return
        }
        var s = current
        if (s != null && s.count == MAX_BATCH) {
            publishCurrent()
            s = null
        }
        if (s == null) {
            s = acquire(reserved = false)
            if (s == null) {
                sampleIndex++
                if (commitStroke) {
                    // The only path that allocates: a stroke to be committed never loses a sample to a full ring.
                    val fresh = Spill(bNote, bSheet, bId, bBrush!!, bSpace, bRev, hasTilt, hasOrientation, beganInRing = true, firstIndex = sampleIndex - 1)
                    fresh.add(x, y, pressure, tilt, orientation, elapsedSince(timeMs))
                    spill = fresh
                } else {
                    // Counted by index only: the next published batch carries a first_index that skips this one.
                    dropped.incrementAndGet()
                }
                return
            }
            s.kind = Kind.SAMPLES
            s.firstIndex = sampleIndex
            s.count = 0
            current = s
        }
        val n = s.count
        s.x[n] = x; s.y[n] = y; s.pressure[n] = pressure
        s.tilt[n] = tilt; s.orientation[n] = orientation
        s.elapsedMs[n] = elapsedSince(timeMs)
        s.eventNs = timeNs
        s.count = n + 1
        sampleIndex++
    }

    private fun elapsedSince(timeMs: Long): Int = (timeMs - startMs).coerceIn(0L, Int.MAX_VALUE.toLong()).toInt()

    /** End of one input batch: everything added since the last call goes out as one frame. */
    fun flush() {
        if (current != null) publishCurrent()
    }

    private fun publishCurrent() {
        val s = current ?: return
        current = null
        // The slot was acquired at the tail and nothing else publishes in between.
        publish()
    }

    /** Pen-up. */
    fun end() {
        if (!open) return
        flush()
        open = false
        var sp = spill
        spill = null
        sp?.total = sampleIndex
        if (sp != null && !sp.beganInRing) {
            // The ring never saw this stroke's Begin: it is finished from the spill alone.
            orphans.add(sp)
            wake?.run()
            return
        }
        val s = acquire(reserved = true)
        if (s == null) {
            // No slot for End. A stroke to be committed still ends: the link thread finishes it from here.
            if (commitStroke) {
                if (sp == null) sp = Spill(bNote, bSheet, bId, bBrush!!, bSpace, bRev, hasTilt, hasOrientation, beganInRing = true, firstIndex = sampleIndex)
                sp.total = sampleIndex
                orphans.add(sp)
                wake?.run()
            }
            return
        }
        s.kind = Kind.END
        s.total = sampleIndex
        s.spill = sp
        publish()
    }

    /** Palm, cancel, pause, lost contact: the stroke is abandoned. */
    fun cancel() {
        if (!open) return
        current = null
        spill = null
        open = false
        val s = acquire(reserved = true) ?: return
        s.kind = Kind.CANCEL
        s.total = sampleIndex
        publish()
    }

    /** A hover position (Stream only). Dropped when the ring is full. */
    fun hover(noteId: String, sheetId: String, x: Float, y: Float, timeMs: Long) {
        if (!enabled) return
        val s = acquire(reserved = false) ?: return
        s.kind = Kind.HOVER
        s.noteId = noteId; s.sheetId = sheetId
        s.hoverX = x; s.hoverY = y; s.eventNs = timeMs * 1_000_000L
        publish()
    }

    /** Link thread: hands every published slot to [sink], oldest first. */
    fun drain(sink: (Slot) -> Unit) {
        var h = head.get()
        val t = tail.get()
        while (h != t) {
            sink(slots[h % slots.size])
            h++
            head.set(h)
        }
    }

    /**
     * Link thread: the strokes that ended with no ring slot for End. Call it before [drain]: everything such a stroke put in the ring
     * was published before it was queued here, so that drain sees all of it.
     */
    fun takeOrphans(): List<Spill> {
        if (orphans.isEmpty()) return emptyList()
        val out = ArrayList<Spill>()
        while (true) out += orphans.poll() ?: break
        return out
    }

    /** Link thread: forgets everything still queued (a reconnect). The pen side's open stroke is unaffected. */
    fun discard() {
        orphans.clear()
        head.set(tail.get())
    }

    companion object {
        /** Samples per slot; an input batch of more goes out as several frames. */
        const val MAX_BATCH = 64
        const val CAPACITY = 128
        const val RESERVED = 8
        /** The most samples one stroke may spill (S.2.2); past it the stroke is cancelled and logged. */
        const val MAX_SPILL = 500_000
    }
}
