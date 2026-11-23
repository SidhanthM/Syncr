package dev.syncr.prototype.link

import dev.syncr.core.Brush
import dev.syncr.core.CoreException
import dev.syncr.core.CoordinateSpace
import dev.syncr.core.KeptStroke
import dev.syncr.core.LinkMessage
import dev.syncr.core.PreviewBody
import dev.syncr.core.PreviewFrame
import dev.syncr.core.SampleChannels
import dev.syncr.core.StrokeCommit
import dev.syncr.core.StrokeVerdict

/**
 * Link thread: turns [PenFeed] slots into preview frames and stroke commits and queues them on the core's send queue.
 * One frame per input batch, in the order they were drawn; the send queue pops them for the socket.
 *
 * Mirror strokes (Canvas space) are preview only. Stream strokes ([PenFeed.Slot.commit]) also keep their samples so
 * the complete stroke goes out as a durable stroke-commit at pen-up. A full pen ring spills instead of dropping ([Spill]), so the
 * stroke is whole; a refused preview frame ends the preview only, never the stroke (deepen-link S.2).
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
    private val encodeSamples: (SampleChannels) -> ByteArray,
    private val log: (String) -> Unit = {},
    val delivery: StrokeDelivery = StrokeDelivery.scratch(),
) {
    /** The session's epoch (from `welcome`); goes in every frame. */
    var epoch = 0L

    /** Where control messages for the current connection go (the scheduler's); set by the client for each connection. */
    var control: ((LinkMessage) -> Unit)? = null
    private var online = false
    private var conn = 0

    /** The Mac confirms strokes by ID, so strokes are kept and outlive a connection. */
    val keeping: Boolean get() = delivery.peerKeeps

    private class Stroke(
        val noteId: String, val sheetId: String, val strokeId: String, val brush: Brush, val space: CoordinateSpace,
        val commit: Boolean, val hasTilt: Boolean, val hasOrientation: Boolean,
        /** The target revision it began at (Stream); the Mac places a stroke sent again by it. */
        val rev: Long = 0,
        /** The connection it began on; 0 when it began with none. Its preview frames go to that connection only. */
        val conn: Int = 0,
    ) {
        var sequence = 0L
        var received = 0
        /** The preview of this stroke ended (refused by the core, or not mirrored); the stroke itself carries on. */
        var previewDead = false
        var lost = false
        val x = ArrayList<Float>(); val y = ArrayList<Float>(); val pressure = ArrayList<Float>()
        val elapsed = ArrayList<UInt>(); val tilt = ArrayList<Float>(); val orientation = ArrayList<Float>()
    }

    private var stroke: Stroke? = null
    private var hoverSequence = 0L
    private var lastPenMs = Long.MIN_VALUE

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

    /** Event times of preview frames pushed and not yet written, for pen-to-write latency. */
    private val pending = ArrayDeque<Long>()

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
        pending.clear()
        retryCommits.clear()
        out.clearPreview()
        // An old connection's unsent commit must not land after reconnect (a kept stroke is sent again at the next welcome).
        while (out.pop() != null) { }
        delivery.boxIfOpen?.disconnected()
        if (keeping) return
        feed.discard()
        stroke?.takeIf { it.commit }?.let { log("stream stroke cancel id=${it.strokeId.take(8)} samples=${it.received} reason=connection reset") }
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
        conn = delivery.nextConnection()
        if (!keep) return
        delivery.box.connected(clock.nowMs().toULong())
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
            is StrokeVerdict.Refused -> log("stream stroke refused by the Mac id=${id.take(8)} reason=${verdict.reason} parked in ${box.refusedDir()} kept=${c.waiting}")
        }
    }

    /** Called after each preview frame is written; returns microseconds from pen event to this write, if it can tell. */
    fun onFrameWritten(message: ByteArray): Long? {
        if (Wire.kind(message) != Wire.KIND_PREVIEW || message.size < 3 || message[2].toInt() != BODY_SAMPLES) return null
        val event = pending.removeFirstOrNull() ?: return null
        if (out.queuedPreviewBytes() == 0L) pending.clear() // frames may have merged or dropped: don't drift
        return (clock.nowMs() - event) * 1000
    }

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
        val s = Stroke(slot.noteId, slot.sheetId, slot.strokeId, brush, slot.space, slot.commit, slot.hasTilt, slot.hasOrientation,
            rev = slot.revision, conn = if (online) conn else 0)
        if (keeping && !online && !slot.commit) s.previewDead = true
        stroke = s
        if (s.commit) log("stream stroke begin id=${s.strokeId.take(8)} note=${s.noteId.take(8)} sheet=${s.sheetId.take(8)} rev=${slot.revision}")
        push(s, PreviewBody.Begin(brush, slot.revision.toUInt(), slot.space))
    }

    private fun samples(slot: PenFeed.Slot) {
        val s = stroke ?: return
        if (slot.firstIndex != s.received) s.lost = true
        val n = slot.count
        val channels = SampleChannels(
            slot.x.slice(0 until n), slot.y.slice(0 until n), slot.pressure.slice(0 until n),
            (0 until n).map { slot.elapsedMs[it].toUInt() },
            if (s.hasTilt) slot.tilt.slice(0 until n) else null,
            if (s.hasOrientation) slot.orientation.slice(0 until n) else null,
        )
        // The durable copy is collected first and whatever happens to the preview (S.2.3).
        if (s.commit && !s.lost) {
            s.x += channels.x; s.y += channels.y; s.pressure += channels.pressure; s.elapsed += channels.elapsedMs
            channels.tilt?.let { s.tilt += it }
            channels.orientation?.let { s.orientation += it }
        }
        s.received = slot.firstIndex + n
        if (s.previewDead) return
        if (push(s, PreviewBody.Samples(slot.firstIndex.toUInt(), channels)) && live(s)) {
            pending.addLast(slot.eventMs)
            if (pending.size > MAX_PENDING) pending.removeFirst()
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
        if (spill != null && spill.count > 0) {
            if (spill.firstIndex != s.received) s.lost = true
            else if (s.commit && !s.lost) {
                for (i in 0 until spill.count) {
                    s.x += spill.x[i]; s.y += spill.y[i]; s.pressure += spill.pressure[i]; s.elapsed += spill.elapsedMs[i].toUInt()
                    if (s.hasTilt) s.tilt += spill.tilt[i]
                    if (s.hasOrientation) s.orientation += spill.orientation[i]
                }
            }
            s.received = spill.firstIndex + spill.count
        }
        if (!s.commit) {
            if (s.previewDead) return
            if (total != s.received) s.lost = true // the tail was dropped: no gap shows in first_index
            if (!push(s, PreviewBody.End(total.toUInt()))) return
            strokesEnded++
            return
        }
        if (total != s.received) s.lost = true
        if (s.lost || spill?.overflowed == true) {
            // A durable stroke must be whole. Say so on the preview and save nothing; the reason is in the log.
            val why = if (spill?.overflowed == true) "more than ${PenFeed.MAX_SPILL} samples while the link was busy" else "pen queue lost a batch"
            log("stream stroke cancel id=${s.strokeId.take(8)} samples=$total reason=$why; not committed")
            if (!s.previewDead) push(s, PreviewBody.Cancel)
            return
        }
        if (!s.previewDead) {
            // Spilled samples had no live frames, so the Mac's preview has a gap: it is cancelled and the commit draws the stroke whole.
            if (spill != null && spill.count > 0) push(s, PreviewBody.Cancel) else push(s, PreviewBody.End(total.toUInt()))
        }
        strokesEnded++
        log("stream stroke end id=${s.strokeId.take(8)} samples=$total${if (spill != null && spill.count > 0) " spilled=${spill.count}" else ""}")
        if (s.x.isNotEmpty()) commit(s)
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
                val s = Stroke(sp.noteId, sp.sheetId, sp.strokeId, sp.brush, sp.space, true, sp.hasTilt, sp.hasOrientation, rev = sp.revision, conn = 0)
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
        val commit = try {
            StrokeCommit(s.noteId, s.sheetId, s.strokeId, s.brush, s.space, encodeSamples(channelsOf(s)))
        } catch (e: CoreException) {
            // Bad values (a NaN from the digitiser, a pressure out of range): drop what cannot be written, clamp the rest, commit what is left.
            val fixed = repaired(s)
            if (fixed == null) {
                log("stroke commit not built id=${s.strokeId.take(8)} reason=${e.javaClass.simpleName}; no usable sample left")
                return
            }
            try {
                StrokeCommit(s.noteId, s.sheetId, s.strokeId, s.brush, s.space, encodeSamples(fixed)).also {
                    log("stroke repaired id=${s.strokeId.take(8)} samples=${fixed.x.size} of ${s.x.size} reason=${e.javaClass.simpleName}")
                }
            } catch (e2: CoreException) {
                log("stroke commit not built id=${s.strokeId.take(8)} reason=${e2.javaClass.simpleName}")
                return
            }
        }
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

    private fun channelsOf(s: Stroke) = SampleChannels(
        s.x, s.y, s.pressure, s.elapsed, if (s.hasTilt) s.tilt else null, if (s.hasOrientation) s.orientation else null,
    )

    /** The stroke's samples without any the core would refuse; null when none is left. */
    private fun repaired(s: Stroke): SampleChannels? {
        val keep = ArrayList<Int>()
        for (i in s.x.indices) {
            if (!s.x[i].isFinite() || !s.y[i].isFinite() || !s.pressure[i].isFinite()) continue
            if (s.hasTilt && !s.tilt[i].isFinite()) continue
            if (s.hasOrientation && !s.orientation[i].isFinite()) continue
            keep += i
        }
        if (keep.isEmpty()) return null
        var last = 0u
        val elapsed = keep.map { i -> maxOf(last, s.elapsed[i]).also { last = it } }
        return SampleChannels(
            keep.map { s.x[it] }, keep.map { s.y[it] }, keep.map { s.pressure[it].coerceIn(0f, 1f) }, elapsed,
            if (s.hasTilt) keep.map { s.tilt[it].coerceIn(0f, HALF_PI) } else null,
            if (s.hasOrientation) keep.map { s.orientation[it].coerceIn(-PI_F, PI_F) } else null,
        )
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
        if (!s.previewDead) push(s, PreviewBody.Cancel)
    }

    private fun hover(slot: PenFeed.Slot) {
        if (keeping && !online) return
        frame(slot.noteId, slot.sheetId, null, hoverSequence++, PreviewBody.Hover(slot.hoverX, slot.hoverY))
    }

    /**
     * Preview frames go only on the connection the stroke began on. A Mac that does not confirm strokes gets today's behaviour: a
     * connection that ends cancels what was in flight, so there is no stroke from an older connection to tell apart.
     */
    private fun live(s: Stroke) = !keeping || (online && s.conn == conn)

    private fun push(s: Stroke, body: PreviewBody): Boolean {
        if (!live(s)) return true
        val ok = frame(s.noteId, s.sheetId, s.strokeId, s.sequence, body)
        if (!ok) {
            // The core refused the preview (a bad value): the preview is cancelled, the stroke itself carries on and is committed.
            s.previewDead = true
            if (s.commit) log("stream stroke preview stopped id=${s.strokeId.take(8)} reason=preview refused; the stroke is still kept")
            if (body !is PreviewBody.Cancel) frame(s.noteId, s.sheetId, s.strokeId, s.sequence + 1, PreviewBody.Cancel)
        }
        s.sequence++
        return ok
    }

    private fun frame(noteId: String, sheetId: String, strokeId: String?, sequence: Long, body: PreviewBody): Boolean = try {
        out.push(PreviewFrame(epoch.toUInt(), noteId, sheetId, strokeId, sequence.toUInt(), clock.nowMs().toULong(), body))
        framesQueued++
        true
    } catch (e: CoreException) {
        log("preview frame refused: ${e.javaClass.simpleName}")
        false
    }

    private companion object {
        const val BODY_SAMPLES = 2
        const val MAX_PENDING = 512
        const val PEN_GRACE_MS = 400L
        const val OPEN_STROKE_MS = 3_000L
        const val DUE_CHECK_MS = 250L
        const val MAX_PLACEMENTS = 32
        val HALF_PI = (Math.PI / 2).toFloat()
        val PI_F = Math.PI.toFloat()
    }
}
