package dev.syncr.prototype.link

import dev.syncr.core.GoneNote
import dev.syncr.core.InkOut
import dev.syncr.core.InkSend
import dev.syncr.core.InkStroke
import dev.syncr.core.PeerDelete
import dev.syncr.core.StrokeCommit
import java.io.File

/** A monotonic millisecond clock. Differences only: this is what `sent_ms` and ping `at` carry. */
fun interface Clock {
    fun nowMs(): Long

    /** The same clock in nanoseconds (what pen-to-write is timed with); a clock that only has milliseconds scales them up. */
    fun nowNs(): Long = nowMs() * 1_000_000L

    companion object {
        /** `System.nanoTime` is CLOCK_MONOTONIC on Android, the same base as `MotionEvent.eventTime` and `eventTimeNanos`. */
        val SYSTEM: Clock = object : Clock {
            override fun nowMs() = System.nanoTime() / 1_000_000
            override fun nowNs() = System.nanoTime()
        }
    }
}

/** Where the Mac listens. [macId] is known when it came from discovery (TXT `id`). */
data class Endpoint(val host: String, val port: Int, val name: String? = null, val macId: String? = null, /** Bluetooth only: no address, the paired Mac is found by its service. */ val bluetooth: Boolean = false) {
    override fun toString() = if (bluetooth) "${name ?: "the Mac"} by Bluetooth" else "$host:$port"

    companion object {
        fun bluetooth(pairing: Pairing) = Endpoint("", 0, pairing.macName, pairing.macId, bluetooth = true)
    }
}

/** What pairing leaves on the phone: the Mac's ID and name, and the token it issued. */
data class Pairing(val macId: String, val macName: String, val token: String)

/** The phone's identity and its one pairing, kept by the Android shell in app-private preferences. */
interface PairingStore {
    /** 32 hex characters, generated once per install. */
    fun phoneId(): String
    fun pairing(): Pairing?
    fun save(pairing: Pairing)
    /** Forgets the pairing, and with it what the Mac's paper was. */
    fun forget()
    /** Whether the Mac's page was dark when it last said (themes-v1); null before it has. */
    fun paper(): Boolean?
    fun savePaper(dark: Boolean)
}

/** The phone's notes as the sync sender sees them. Both calls block and may run on any link-side thread. */
interface NoteSource {
    /** Every non-deleted note with its `local_sequence`. */
    fun list(): List<NoteMeta>

    /** The core's `export_copy` of [id] into [dest]; the exported sequence, or null when the note is gone. */
    fun exportCopy(id: String, dest: File): Long?

    /** Operation-set digests of [ids] (absent when a note is gone). Blocking. */
    fun digests(ids: List<String>): Map<String, NoteDigest> = emptyMap()

    /** IDs of the notes deleted here. Blocking. */
    fun trash(): List<String> = emptyList()

    /** Every delete made here that the Mac is to be told of. Blocking. */
    fun deletes(): List<GoneNote> = emptyList()

    /** The Mac's delete; a note on screen is saved and closed first. Blocking. */
    fun applyDelete(delete: GoneNote): PeerDelete = PeerDelete.NOTHING

    /** The Mac kept a note deleted here: true when the record is taken back, so that its copy can be taken. Blocking. */
    fun takeBack(id: String): Boolean = false

    /**
     * Puts a verified Mac copy of note [id], staged at [file], into the library: installs it, merges it into the
     * note, or rebases the note onto it when the merge rejects operations. Blocking; the caller deletes [file] after.
     */
    fun applyCopy(id: String, file: File): CopyOutcome = CopyOutcome.Refused("not supported")

    /**
     * True while the note on screen is [id] and its editor has a change staged but not yet stored: a merge then is refused.
     * [applyCopy] and [applyDelta] wait for the editor's saves first; one still refused while this is true is tried again
     * (remaining-v1 L.4). Cheap; any thread.
     */
    fun editing(id: String): Boolean = false

    /** Delta sync: the newest operation ID per author (author to ID) this phone holds for [id], or null when it has no such note. Blocking. */
    fun heads(id: String): Map<String, String>? = null

    /**
     * Delta sync: writes into [dest] only the operations of [id] that a peer holding [base] (author to newest ID) lacks. Null when a delta
     * cannot or should not be used (unknown note, no common ground, no smaller than a copy): the caller sends a whole copy then. Blocking.
     */
    fun exportDelta(id: String, base: Map<String, String>, dest: File): DeltaExport? = null

    /**
     * Delta sync: merges the verified delta [file] for note [id]. [CopyOutcome.Applied.how] is `delta` when it applied
     * cleanly and left nothing missing, `delta-short` when it did not (rejected operations, or fewer operations from some
     * author than the sender has): the caller then asks for a whole copy. Blocking; the caller deletes [file] after.
     */
    fun applyDelta(id: String, file: File): CopyOutcome = CopyOutcome.Refused("not supported")
}

/** A delta as written: the note's sequence when it was, and how many operations it holds. */
data class DeltaExport(val seq: Long, val operations: Int)

/** A note's operation set: how many operations and the SHA-256 hex over their sorted IDs. */
data class NoteDigest(val digest: String, val ops: Long)

sealed interface CopyOutcome {
    /** [how] is `installed`, `merged` or `rebased`; [rejected] counts operations of the other side that did not apply. */
    data class Applied(val seq: Long, val digest: NoteDigest, val how: String, val rejected: Int = 0) : CopyOutcome
    data class Refused(val reason: String) : CopyOutcome
}

/**
 * The core's live ink queue (`InkOut`) as the link uses it, so schedulers can be tested with a stand-in. Link thread only. Every
 * frame of a stroke names the stroke ([InkStroke]: its IDs, brush and epoch, given once at Begin); a batch of samples
 * is one byte array in the Samples body's layout ([BatchPacker]). True from a frame call means the frame was queued; false that it
 * was refused (a value out of range) or not asked for.
 */
interface PreviewOut {
    fun begin(stroke: InkStroke, sequence: Long, sentMs: Long): Boolean
    /** With [collect] the batch is added to what the stroke will commit, first and whatever happens to the preview. */
    fun samples(stroke: InkStroke, batch: ByteArray, sequence: Long, sentMs: Long, preview: Boolean, collect: Boolean): Boolean
    fun end(stroke: InkStroke, sequence: Long, total: Int, sentMs: Long): Boolean
    fun cancel(stroke: InkStroke, sequence: Long, sentMs: Long): Boolean
    fun hover(epoch: Long, noteId: String, sheetId: String, sequence: Long, x: Float, y: Float, sentMs: Long): Boolean
    fun commit(commit: StrokeCommit)
    /** The next thing to write, ready for the socket (and the second path); null when nothing is queued. */
    fun pop(): InkSend?
    fun queuedPreviewBytes(): Long
    /** The connection reached `welcome`: preview frames are numbered from here, as the Mac counts them. */
    fun welcomed()
    /** The Mac takes preview frames as datagrams too, starting with [key]. */
    fun secondPath(key: Long)
    /** The Mac takes preview frames by Bluetooth LE too, payloads starting with [key] of at most [payload] bytes (0: off). */
    fun bluetoothPath(key: Long, payload: Int) {}
    /** The connection ended: everything queued goes, with the numbering and the second path. */
    fun reset()
}

class CorePreviewOut(private val queue: InkOut = InkOut()) : PreviewOut {
    override fun begin(stroke: InkStroke, sequence: Long, sentMs: Long) = queue.begin(stroke, sequence.toUInt(), sentMs.toULong())
    override fun samples(stroke: InkStroke, batch: ByteArray, sequence: Long, sentMs: Long, preview: Boolean, collect: Boolean) =
        queue.samples(stroke, batch, sequence.toUInt(), sentMs.toULong(), preview, collect)
    override fun end(stroke: InkStroke, sequence: Long, total: Int, sentMs: Long) = queue.end(stroke, sequence.toUInt(), total.toUInt(), sentMs.toULong())
    override fun cancel(stroke: InkStroke, sequence: Long, sentMs: Long) = queue.cancel(stroke, sequence.toUInt(), sentMs.toULong())
    override fun hover(epoch: Long, noteId: String, sheetId: String, sequence: Long, x: Float, y: Float, sentMs: Long) =
        queue.hover(epoch.toUInt(), noteId, sheetId, sequence.toUInt(), x, y, sentMs.toULong())
    override fun commit(commit: StrokeCommit) = queue.commit(commit)
    override fun pop(): InkSend? = queue.pop()
    override fun queuedPreviewBytes(): Long = queue.queuedPreviewBytes().toLong()
    override fun welcomed() = queue.welcomed()
    override fun secondPath(key: Long) = queue.secondPath(key.toULong())
    override fun bluetoothPath(key: Long, payload: Int) = queue.bluetoothPath(key.toULong(), payload.coerceAtLeast(0).toUInt())
    override fun reset() = queue.reset()
}

/**
 * Packs a pen batch into the Samples body's own layout (first index u32, count u16, channel mask u8, then x, y, pressure, elapsed ms,
 * tilt, orientation, little-endian, `count` values each), the form the core takes it in. Arrays of a pen ring batch's sizes are made
 * once and reused (the core copies the bytes when called); a larger batch (a spill) gets its own. Link thread only.
 */
class BatchPacker {
    private val reused = arrayOfNulls<ByteArray>(size(PenFeed.MAX_BATCH, tilt = true, orientation = true) + 1)

    fun pack(first: Int, n: Int, x: FloatArray, y: FloatArray, pressure: FloatArray, elapsedMs: IntArray, tilt: FloatArray?, orientation: FloatArray?, from: Int = 0): ByteArray {
        val length = size(n, tilt != null, orientation != null)
        val out = if (length < reused.size) reused[length] ?: ByteArray(length).also { reused[length] = it } else ByteArray(length)
        putInt(out, 0, first)
        out[4] = n.toByte(); out[5] = (n ushr 8).toByte()
        out[6] = ((if (tilt != null) 1 else 0) or (if (orientation != null) 2 else 0)).toByte()
        var at = 7
        for (i in from until from + n) { putInt(out, at, x[i].toRawBits()); at += 4 }
        for (i in from until from + n) { putInt(out, at, y[i].toRawBits()); at += 4 }
        for (i in from until from + n) { putInt(out, at, pressure[i].toRawBits()); at += 4 }
        for (i in from until from + n) { putInt(out, at, elapsedMs[i]); at += 4 }
        if (tilt != null) for (i in from until from + n) { putInt(out, at, tilt[i].toRawBits()); at += 4 }
        if (orientation != null) for (i in from until from + n) { putInt(out, at, orientation[i].toRawBits()); at += 4 }
        return out
    }

    private companion object {
        fun size(n: Int, tilt: Boolean, orientation: Boolean) = 7 + n * 4 * (4 + (if (tilt) 1 else 0) + (if (orientation) 1 else 0))

        fun putInt(out: ByteArray, at: Int, v: Int) {
            out[at] = v.toByte(); out[at + 1] = (v ushr 8).toByte(); out[at + 2] = (v ushr 16).toByte(); out[at + 3] = (v ushr 24).toByte()
        }
    }
}

/** Work for the link thread, and for a helper thread that may block (export, hashing). */
interface LinkLoop {
    /** Runs [task] on the link thread, soon. Safe from any thread. */
    fun post(task: Runnable)

    /** Runs [task] off the link thread. */
    fun background(task: Runnable)
}

enum class Phase { IDLE, CONNECTING, NEEDS_CODE, CONNECTED }

/** What the UI shows of a session. [triesLeft] is known after a wrong code; [message] is a short reason for the last failure. */
data class SessionStatus(
    val phase: Phase = Phase.IDLE,
    val macName: String? = null,
    val triesLeft: Int? = null,
    val message: String? = null,
)

/** A rectangle on the note's canvas, in canvas units. */
data class CanvasRect(val x: Double, val y: Double, val w: Double, val h: Double) {
    val right get() = x + w
    val bottom get() = y + h
}

/**
 * The Mac's active note, from `target`. [noteId] is null when there is none. The pad's fields (rework-v1 §V) are null
 * when the Mac sends none: [frame] is the pen frame while the pad is in Local mode, [view] the canvas the Mac's window
 * shows, [pageHeight] how far down the page goes.
 */
data class StreamTarget(
    val noteId: String? = null, val sheetId: String? = null, val writable: Boolean = false,
    val frame: CanvasRect? = null, val view: CanvasRect? = null, val pageHeight: Double? = null,
    /** The note's pages' bounds in canvas units, which the pen frame stays inside; null for a canvas. */
    val paper: CanvasRect? = null,
) {
    /** Stream draws only into a writable note with a sheet. */
    val usable get() = noteId != null && sheetId != null && writable
}
