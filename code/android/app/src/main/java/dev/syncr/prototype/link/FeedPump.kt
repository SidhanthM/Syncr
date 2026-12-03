package dev.syncr.prototype.link

import dev.syncr.core.Brush
import dev.syncr.core.CoreException
import dev.syncr.core.CoordinateSpace
import dev.syncr.core.InkStroke
import dev.syncr.core.KeptStroke
import dev.syncr.core.LinkMessage
import dev.syncr.core.StrokeCommit
import dev.syncr.core.StrokeVerdict

/**
 * Link thread: turns [PenFeed] slots into preview frames and stroke commits on the core's live ink queue ([PreviewOut]). One frame
 * per input batch, in the order they were drawn, each batch handed to the core once, packed ([BatchPacker]); the queue pops them
 * ready for the socket.
 *
 * Mirror strokes (Canvas space) are preview only. Stream strokes ([PenFeed.Slot.commit]) also have their samples collected by the
 * core, from the same batches, so the complete stroke goes out as a durable stroke-commit at pen-up. A full pen ring spills instead of
 * dropping ([Spill]), so the stroke is whole; a refused preview frame ends the preview only, never the stroke (deepen-link S.2).
 *
 * With a Mac that confirms strokes ([StrokeDelivery.peerKeeps]) a finished Stream stroke is kept in the core's outbox (on disk)
 * until the Mac's verdict, sent again on every new connection and when the Mac says "later", and a stroke still being drawn when
 * the connection drops goes on collecting samples (the pen ring is drained even with no connection) and is committed when it ends;
 * it never gets preview frames on a connection it did not begin on.
 */
class FeedPump(
    private val feed: PenFeed,
    private val out: PreviewOut,
    private val clock: Clock,
    private val log: (String) -> Unit = {},
    val delivery: StrokeDelivery = StrokeDelivery.scratch(),
) {
    /** The session's epoch (from `welcome`); goes in every frame. */
    var epoch = 0L

    /** Where control messages for the current connection go (the scheduler's); set by the session at each welcome. */
    var control: ((LinkMessage) -> Unit)? = null
    private var online = false
    private var conn = 0

    /** The Mac confirms strokes by ID, so strokes are kept and outlive a connection. */
    val keeping: Boolean get() = delivery.peerKeeps

    private class Stroke(
        val noteId: String, val sheetId: String, val strokeId: String, brush: Brush, space: CoordinateSpace,
        val commit: Boolean, val hasTilt: Boolean, val hasOrientation: Boolean,
        /** The target revision it began at (Stream); the Mac places a stroke sent again by it. */
        val rev: Long = 0,
        /** The connection it began on; 0 when it began with none. Its preview frames go to that connection only. */
        val conn: Int = 0,
        epoch: Long = 0,
    ) {
        /** The stroke in the core: what each of its frames says, and the samples collected for its commit. */
        val ink = InkStroke(noteId, sheetId, strokeId, brush, space, rev.toUInt(), epoch.toUInt(), hasTilt, hasOrientation)
        var sequence = 0L
        var received = 0
        /** The preview of this stroke ended (refused by the core, or not mirrored); the stroke itself carries on. */
        var previewDead = false
        var lost = false
    }

    /** Written by the link thread; read by the watchdog too ([penActive]), as is [lastPenMs]. */
    @Volatile private var stroke: Stroke? = null
    private val packer = BatchPacker()
    private var hoverSequence = 0L
    @Volatile private var lastPenMs = Long.MIN_VALUE

    /**
     * True while the pen wrote or hovered within [graceMs] (longer inside an open stroke: a pen held still sends
     * nothing). File chunks wait meanwhile: they share the socket, so whatever is already in its send buffer goes out
     * ahead of the next pen frame.
     */
    fun penActive(graceMs: Long = PEN_GRACE_MS): Boolean =
        lastPenMs != Long.MIN_VALUE && clock.nowMs() - lastPenMs < if (stroke != null) OPEN_STROKE_MS else graceMs
    private class Queued(val commit: StrokeCommit, val kept: Boolean)
    private val retryCommits = ArrayDeque<Queued>()

    /** Strokes that ended with no ring slot for End, polled from the feed; finished when the stroke they end is the open one. */
    private val orphans = ArrayDeque<Spill>()

    /** The Mac's echoed placement of the last few target revisions (S.4.2). */
    private val placements = LinkedHashMap<Long, List<Double>>()
    private var lastDueMs = 0L

    /**
     * Preview frames pushed and not yet written, oldest first, for the phone's two latency figures: each one's pen event time and the
     * time this thread took its batch from the ring (ns). A fixed ring, so a frame costs no allocation; past [MAX_PENDING] the oldest goes.
     */
    private val pendingEvent = LongArray(MAX_PENDING)
    private val pendingPump = LongArray(MAX_PENDING)
    private var pendingHead = 0
    private var pendingSize = 0

    private fun pendingAdd(eventNs: Long, pumpNs: Long) {
        if (pendingSize == MAX_PENDING) { pendingHead = (pendingHead + 1) % MAX_PENDING; pendingSize-- }
        val i = (pendingHead + pendingSize) % MAX_PENDING
        pendingEvent[i] = eventNs; pendingPump[i] = pumpNs
        pendingSize++
    }

    /**
     * Pen event to the moment this thread took the batch from the ring, in µs, of the frame [onFrameWritten] last timed: the part of
     * the pen's path before the frame's `sent_ms` (the Mac's `phone-pump-to-mac-presented` starts there).
     */
    var lastEventToPumpUs = 0L
        private set

    /** Strokes this pump has finished, for tests and the probe. */
    var strokesEnded = 0
        private set
    var commitsQueued = 0
        private set

    /** Preview frames handed to the send queue (volatile: read by the probe from another thread). */
    @Volatile var framesQueued = 0
        private set

    fun pump() {
        retryCommits()
        if (online && keeping) {
            val now = clock.nowMs()
            if (now - lastDueMs >= DUE_CHECK_MS) { lastDueMs = now; sendDue() }
        }
        // Orphans first: everything such a stroke put in the ring was published before it was queued, so this drain sees all of it.
        orphans += feed.takeOrphans()
        feed.drain(::handle)
        finishOrphans(atEnd = true)
    }

    /**
     * A connection begins or ends: nothing sent on the old one carries over, and nothing is sent until [goOnline]. Without stroke
     * keeping, a stroke in flight is cancelled and the pen ring emptied. With it they stay: the strokes belong to the pen, and
     * a stroke kept but not confirmed is sent again on the next connection.
     */
    fun reset() {
        online = false
        hoverSequence = 0
        pendingSize = 0
        retryCommits.clear()
        // An old connection's unsent commit must not land after reconnect (a kept stroke is sent again at the next welcome).
        out.reset()
        delivery.boxIfOpen?.disconnected()
        if (keeping) return
        feed.discard()
        stroke?.takeIf { it.commit }?.let { log("stream stroke cancel id=${it.strokeId.take(8)} samples=${it.received} reason=connection reset") }
        stroke?.ink?.destroy()
        stroke = null
        orphans.clear()
    }

    /**
     * The session reached `welcome` ([keep]: the Mac confirms strokes by ID). Frames and commits go to the Mac from now. With
     * keeping, every stroke the Mac has not confirmed goes again: a view-relative one is preceded by `stroke_rev`, so it is placed
     * by the revision it began at, and the Mac saves a given stroke ID once.
     */
    fun goOnline(keep: Boolean) {
        delivery.peerKeeps = keep
        online = true
        out.welcomed()
        conn = delivery.nextConnection()
        if (!keep) return
        delivery.box.connected()
        lastDueMs = clock.nowMs()
        sendDue()
    }

    /** The Mac's placement of target revision [rev] (the `vp` of a `target`), kept for the strokes begun at it. */
    fun notePlacement(rev: Long, vp: List<Double>) {
        placements[rev] = vp
        while (placements.size > MAX_PLACEMENTS) placements.remove(placements.keys.first())
    }

    /** Hands everything the outbox says is due to the send queue: new strokes, "later" retries, the safety net. */
    private fun sendDue() {
        for (k in delivery.box.due(clock.nowMs().toULong())) send(k)
    }

    private fun send(k: KeptStroke) {
        if (k.commit.space == CoordinateSpace.VIEW_RELATIVE) control?.invoke(LinkMessage.StrokeRev(k.commit.strokeId, k.rev.toLong(), k.vp))
        queueCommit(k.commit, kept = true, again = true)
    }

    /** The Mac's verdict on a stroke. [ok]: it is in the note. Otherwise [why] says what to do (S.4.1); none is an old Mac's refusal. */
    fun onAck(id: String, ok: Boolean, why: String? = null) {
        val verdict = when {
            ok -> StrokeVerdict.Saved
            why == "later" -> StrokeVerdict.Later
            else -> StrokeVerdict.Refused(why ?: "unknown")
        }
        val box = delivery.boxIfOpen ?: return
        if (!box.resolve(id, verdict, clock.nowMs().toULong())) return
        delivery.persistSoon()
        val c = box.counts()
        when (verdict) {
            StrokeVerdict.Saved -> log("stream stroke confirmed id=${id.take(8)} kept=${c.waiting}")
            StrokeVerdict.Later -> log("stream stroke sent again later id=${id.take(8)} reason=the Mac could not take it now kept=${c.waiting}")
            is StrokeVerdict.Refused -> {
                log("stream stroke refused by the Mac id=${id.take(8)} reason=${verdict.reason} parked in ${box.refusedDir()} kept=${c.waiting}")
                delivery.onRefused(id) // the pad takes it off the glass
            }
        }
    }

    /**
     * Called after each live ink frame is written (link thread, with the time the writer thread's write returned, [writtenNs]), with
     * its body kind and the preview still queued behind it; returns microseconds from pen event to this write, if it can tell.
     */
    fun onFrameWritten(body: Int, queuedPreview: Long, poppedNs: Long = 0L, writtenNs: Long = 0L): Long? {
        if (body != BODY_SAMPLES) return null
        if (pendingSize == 0) return null
        val event = pendingEvent[pendingHead]
        lastEventToPumpUs = (pendingPump[pendingHead] - event) / 1000
        pendingHead = (pendingHead + 1) % MAX_PENDING; pendingSize--
        if (queuedPreview == 0L) pendingSize = 0 // frames may have merged or dropped: don't drift
        val now = if (writtenNs != 0L) writtenNs else clock.nowNs()
        if (PenTrace.enabled) {
            traces.removeFirstOrNull()?.let { PenTrace.record(it, poppedNs, now) }
            if (queuedPreview == 0L) traces.clear()
        }
        return (now - event) / 1000
    }

    /** [PenTrace] stamps of the frames in [pending], in the same order; empty unless tracing. */
    private val traces = ArrayDeque<LongArray>()

    private fun handle(slot: PenFeed.Slot) {
        lastPenMs = clock.nowMs()
        when (slot.kind) {
            PenFeed.Kind.BEGIN -> begin(slot)
            PenFeed.Kind.SAMPLES -> samples(slot)
            PenFeed.Kind.END -> end(slot)
            PenFeed.Kind.CANCEL -> cancel(slot)
            PenFeed.Kind.HOVER -> hover(slot)
        }
    }

    private fun begin(slot: PenFeed.Slot) {
        finishOrphans()
        val brush = slot.brush ?: return
        // A mirror stroke (preview only) has nothing to keep: with no connection it is simply not drawn on the Mac.
        stroke?.ink?.destroy() // a stroke whose end never came (its connection was not kept)
        val s = Stroke(slot.noteId, slot.sheetId, slot.strokeId, brush, slot.space, slot.commit, slot.hasTilt, slot.hasOrientation,
            rev = slot.revision, conn = if (online) conn else 0, epoch = epoch)
        if (keeping && !online && !slot.commit) s.previewDead = true
        stroke = s
        if (s.commit) log("stream stroke begin id=${s.strokeId.take(8)} note=${s.noteId.take(8)} sheet=${s.sheetId.take(8)} rev=${slot.revision}")
        if (!s.previewDead && live(s)) offered(s, out.begin(s.ink, s.sequence, clock.nowMs()))
    }

    private fun samples(slot: PenFeed.Slot) {
        val s = stroke ?: return
        if (slot.firstIndex != s.received) s.lost = true
        val n = slot.count
        s.received = slot.firstIndex + n
        // The durable copy is collected in the same call, first and whatever happens to the preview (S.2.3).
        val collect = s.commit && !s.lost
        val preview = !s.previewDead && live(s)
        if (!collect && !preview) return
        val drainedNs = if (PenTrace.enabled) clock.nowNs() else 0L
        val batch = packer.pack(slot.firstIndex, n, slot.x, slot.y, slot.pressure, slot.elapsedMs,
            if (s.hasTilt) slot.tilt else null, if (s.hasOrientation) slot.orientation else null)
        // One clock read: the frame's `sent_ms` (whole ms, as before) and the pump time the phone's event-to-pump figure ends at.
        val pumpNs = clock.nowNs()
        val queued = out.samples(s.ink, batch, s.sequence, pumpNs / 1_000_000, preview, collect)
        if (!preview) return
        if (offered(s, queued)) {
            pendingAdd(slot.eventNs, pumpNs)
            if (PenTrace.enabled) {
                traces.addLast(longArrayOf(slot.eventNs, PenTrace.flushNs, drainedNs, clock.nowNs(), PenTrace.wokeNs))
                if (traces.size > MAX_PENDING) traces.removeFirst()
            }
        }
    }

    private fun end(slot: PenFeed.Slot) {
        val spill = slot.spill
        slot.spill = null
        val s = stroke ?: return
        stroke = null
        finish(s, slot.total, spill)
    }

    /** The stroke ended: [total] samples were drawn, the last of them possibly in [spill]. */
    private fun finish(s: Stroke, total: Int, spill: Spill?) {
        try { finishStroke(s, total, spill) } finally { s.ink.destroy() }
    }

    private fun finishStroke(s: Stroke, total: Int, spill: Spill?) {
        if (spill != null && spill.count > 0) {
            if (spill.firstIndex != s.received) s.lost = true
            else if (s.commit && !s.lost) collectSpill(s, spill)
            s.received = spill.firstIndex + spill.count
        }
        if (!s.commit) {
            if (s.previewDead) return
            if (total != s.received) s.lost = true // the tail was dropped: no gap shows in first_index
            if (!pushEnd(s, total)) return
            strokesEnded++
            return
        }
        if (total != s.received) s.lost = true
        if (s.lost || spill?.overflowed == true) {
            // A durable stroke must be whole. Say so on the preview and save nothing; the reason is in the log.
            val why = if (spill?.overflowed == true) "more than ${PenFeed.MAX_SPILL} samples while the link was busy" else "pen queue lost a batch"
            log("stream stroke cancel id=${s.strokeId.take(8)} samples=$total reason=$why; not committed")
            if (!s.previewDead) pushCancel(s)
            return
        }
        if (!s.previewDead) {
            // Spilled samples had no live frames, so the Mac's preview has a gap: it is cancelled and the commit draws the stroke whole.
            if (spill != null && spill.count > 0) pushCancel(s) else pushEnd(s, total)
        }
        strokesEnded++
        log("stream stroke end id=${s.strokeId.take(8)} samples=$total${if (spill != null && spill.count > 0) " spilled=${spill.count}" else ""}")
        commit(s)
    }

    /** The spill goes to the core in pieces the batch layout can count (a u16), collected only: spilled samples get no live frames. */
    private fun collectSpill(s: Stroke, spill: Spill) {
        var at = 0
        while (at < spill.count) {
            val n = minOf(SPILL_PIECE, spill.count - at)
            val batch = packer.pack(spill.firstIndex + at, n, spill.x, spill.y, spill.pressure, spill.elapsedMs,
                if (s.hasTilt) spill.tilt else null, if (s.hasOrientation) spill.orientation else null, from = at)
            if (!s.ink.collect(batch)) { s.lost = true; return }
            at += n
        }
    }

    /**
     * Strokes that ended with no ring slot for End finish here: with the open stroke they end (a Begin of the next stroke comes first
     * in the ring only after theirs), or alone when no Begin got in. At [atEnd] (the ring is drained) one that matches no open stroke
     * lost its start with a connection that was not kept; it is logged.
     */
    private fun finishOrphans(atEnd: Boolean = false) {
        val it = orphans.iterator()
        while (it.hasNext()) {
            val sp = it.next()
            if (!sp.beganInRing) {
                it.remove()
                val s = Stroke(sp.noteId, sp.sheetId, sp.strokeId, sp.brush, sp.space, true, sp.hasTilt, sp.hasOrientation, rev = sp.revision, conn = 0, epoch = epoch)
                s.previewDead = true
                log("stream stroke begin id=${s.strokeId.take(8)} note=${s.noteId.take(8)} sheet=${s.sheetId.take(8)} rev=${sp.revision} reason=pen queue full; kept without live ink")
                finish(s, sp.total, sp)
                continue
            }
            val s = stroke
            if (s != null && s.strokeId == sp.strokeId) {
                it.remove()
                stroke = null
                finish(s, sp.total, sp)
            } else if (atEnd) {
                it.remove()
                log("stream stroke cancel id=${sp.strokeId.take(8)} samples=${sp.total} reason=its start was dropped with the connection; not committed")
            }
        }
    }

    private fun commit(s: Stroke) {
        // The core builds the commit from what it collected. Bad values (a NaN from the digitiser, a pressure out of range) are
        // dropped or clamped there and what is left is committed (S.2.4).
        val done = try { s.ink.finish() } catch (e: CoreException) {
            log("stroke commit not built id=${s.strokeId.take(8)} reason=${e.javaClass.simpleName}")
            return
        }
        if (done.total == 0u) return
        val commit = done.commit ?: run {
            log("stroke commit not built id=${s.strokeId.take(8)} reason=bad values; no usable sample left")
            return
        }
        if (done.kept < done.total) log("stroke repaired id=${s.strokeId.take(8)} samples=${done.kept} of ${done.total} reason=bad values")
        if (!keeping) { queueCommit(commit, kept = false); return }
        val kept = KeptStroke(commit, s.rev.toULong(), placements[s.rev])
        val isNew = try { delivery.box.keep(kept) } catch (e: CoreException) {
            // Not a stroke the outbox can hold (an ID that is not one): send it once, as a Mac that does not confirm would get it.
            log("stroke not kept id=${s.strokeId.take(8)} reason=${e.javaClass.simpleName}; sent once")
            if (online) queueCommit(commit, kept = false)
            return
        }
        if (isNew) delivery.persistSoon()
        if (online) sendDue() else log("stream stroke kept id=${s.strokeId.take(8)} reason=no connection; it is sent when the link is back")
    }

    private fun queueCommit(commit: StrokeCommit, kept: Boolean, again: Boolean = false) {
        try {
            out.commit(commit)
            commitsQueued++
            log("stream stroke commit queued id=${commit.strokeId.take(8)}${if (again) " again=true" else ""}")
        } catch (e: CoreException.ResourceLimit) {
            if (e.retryable) {
                retryCommits += Queued(commit, kept) // the durable backlog is full: try again after the socket drains
                log("stream stroke commit waiting id=${commit.strokeId.take(8)} reason=durable queue full")
            } else unsendable(commit, kept, "too large")
        } catch (e: CoreException) {
            unsendable(commit, kept, e.javaClass.simpleName)
        }
    }

    /** The core will never encode this commit: a kept stroke is parked where it can be recovered, not sent again at every connection. */
    private fun unsendable(commit: StrokeCommit, kept: Boolean, reason: String) {
        log("stroke commit refused id=${commit.strokeId.take(8)} reason=$reason")
        if (kept) onAck(commit.strokeId, ok = false, why = "unencodable")
    }

    private fun retryCommits() {
        var n = retryCommits.size
        while (n-- > 0) {
            val q = retryCommits.removeFirst()
            try {
                out.commit(q.commit)
                commitsQueued++
                log("stream stroke commit queued id=${q.commit.strokeId.take(8)}")
            } catch (e: CoreException.ResourceLimit) {
                if (e.retryable) { retryCommits.addFirst(q); return }
                unsendable(q.commit, q.kept, "too large")
            } catch (e: CoreException) {
                unsendable(q.commit, q.kept, e.javaClass.simpleName)
            }
        }
    }

    private fun cancel(slot: PenFeed.Slot) {
        val s = stroke ?: return
        stroke = null
        if (s.commit) log("stream stroke cancel id=${s.strokeId.take(8)} samples=${slot.total} reason=input cancelled; not committed")
        if (!s.previewDead) pushCancel(s)
        s.ink.destroy()
    }

    private fun hover(slot: PenFeed.Slot) {
        if (keeping && !online) return
        if (out.hover(epoch, slot.noteId, slot.sheetId, hoverSequence++, slot.hoverX, slot.hoverY, clock.nowMs())) framesQueued++
        else log("preview frame refused: hover")
    }

    /**
     * Preview frames go only on the connection the stroke began on. A Mac that does not confirm strokes gets today's behaviour: a
     * connection that ends cancels what was in flight, so there is no stroke from an older connection to tell apart.
     */
    private fun live(s: Stroke) = !keeping || (online && s.conn == conn)

    private fun pushEnd(s: Stroke, total: Int): Boolean = !live(s) || offered(s, out.end(s.ink, s.sequence, total, clock.nowMs()))

    private fun pushCancel(s: Stroke): Boolean = !live(s) || offered(s, out.cancel(s.ink, s.sequence, clock.nowMs()), cancelling = true)

    /**
     * A preview frame of [s] was offered to the core and [queued] says whether it took it. A refusal (a bad value) cancels the preview;
     * the stroke itself carries on and is committed.
     */
    private fun offered(s: Stroke, queued: Boolean, cancelling: Boolean = false): Boolean {
        if (queued) framesQueued++
        else {
            log("preview frame refused")
            s.previewDead = true
            if (s.commit) log("stream stroke preview stopped id=${s.strokeId.take(8)} reason=preview refused; the stroke is still kept")
            if (!cancelling && out.cancel(s.ink, s.sequence + 1, clock.nowMs())) framesQueued++
        }
        s.sequence++
        return queued
    }

    private companion object {
        const val BODY_SAMPLES = 2
        /** Spilled samples handed to the core per call (the batch layout counts in a u16). */
        const val SPILL_PIECE = 16_384
        const val MAX_PENDING = 512
        val PEN_GRACE_MS = LINK_TIMINGS.phoneHoldMs.toLong()
        val OPEN_STROKE_MS = LINK_TIMINGS.phoneOpenStrokeHoldMs.toLong()
        const val DUE_CHECK_MS = 250L
        const val MAX_PLACEMENTS = 32
    }
}
