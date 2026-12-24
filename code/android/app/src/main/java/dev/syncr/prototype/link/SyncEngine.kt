package dev.syncr.prototype.link

import dev.syncr.core.ApplyResult
import dev.syncr.core.CoreException
import dev.syncr.core.ExportResult
import dev.syncr.core.FileOffer
import dev.syncr.core.GoneNote
import dev.syncr.core.IncomingStep
import dev.syncr.core.LinkMessage
import dev.syncr.core.LinkRole
import dev.syncr.core.OwnDigest
import dev.syncr.core.PeerDelete
import dev.syncr.core.SyncAction
import dev.syncr.core.SyncMemory
import dev.syncr.core.SyncPlan
import java.io.File
import java.io.FileOutputStream
import java.security.MessageDigest

/**
 * The phone's side of note sync, as an adapter over the core's [SyncPlan] (deepen-link P.3). The plan decides which note to ask
 * for, announce and send, and when a transfer is refused, retried or given up; this does what it says: reads digests and heads
 * and exports off the link thread, stages, hashes and merges incoming files, streams chunks, and waits for the phone's editor.
 * The session drives the phone-to-Mac half here and hands the Mac's files to [receiver].
 *
 * Phone to Mac (wifi-link-v0 §3.3):
 * - After `welcome` ([welcome]): every non-deleted note, as `notes` messages.
 * - A changed note is told to the Mac at once (latency-v1 T.3), when its digest differs from the last one told. A Mac known to
 *   hold everything older gets just the new operations as a delta nobody asked for; otherwise it gets a `notes` announcement
 *   and asks.
 * - On `want`: `export_copy` into the temp folder off the link thread, SHA-256, then `file`, chunks, `file_end`, one transfer at
 *   a time; the temp file is deleted once sent. `have` completes it; `file_error` retries once per connection.
 *
 * Link thread only, except [LinkLoop.background] blocks, the files thread and the merge thread. The plan is never asked anything
 * that blocks and never calls back: its results to work done elsewhere come back as events on the link thread, and a result that
 * comes after the connection ended is dropped by the plan.
 */
internal class SyncEngine(
    private val source: NoteSource,
    private val scheduler: SendScheduler,
    private val loop: LinkLoop,
    private val clock: Clock,
    private val tempDir: File,
    private val log: (String) -> Unit = {},
    /** Told when the Mac confirms a note with `have`; the probe and tests watch it. */
    private val onDelivered: (id: String, seq: Long) -> Unit = { _, _ -> },
    /** Told when the Mac asks for notes. */
    private val onWanted: (List<String>) -> Unit = {},
    private val disk: BulkDisk = BulkDisk.REAL,
    /** Where transfer files are read and written, off the link thread; null does it on the caller's thread (tests). */
    private val files: java.util.concurrent.Executor? = null,
    /** Where Mac files are merged into the library (see [SyncReceiver]); null uses [LinkLoop.background]. */
    private val applier: java.util.concurrent.Executor? = null,
    /** What outlives a connection: the operation sets whose copy gained nothing. Shared by the clients of one app run. */
    memory: SyncMemory = SyncMemory(),
) {
    val plan = SyncPlan(LinkRole.PHONE, memory)

    /** Mac to phone sync; the session routes the Mac's `notes`, `file`, chunks and `file_end` to it. */
    val receiver = SyncReceiver(this)

    private class Out(val xfer: Long, val id: String, val file: File, val stream: FileStream) {
        var sent = false
    }

    private class Inbound(val offer: FileOffer, val file: File, val out: FileOutputStream) {
        /** The files thread's. */
        val hash: MessageDigest = MessageDigest.getInstance("SHA-256")
        @Volatile var failed = false
        /** This file has been given up: the plan knows, and what was staged is going. */
        var reported = false
    }

    /** Bytes of chunks handed to [files] and not yet written. */
    val backlog = java.util.concurrent.atomic.AtomicLong()

    /** Bytes of chunk messages the reader has posted to the link thread and the link thread has not yet taken. */
    val posted = java.util.concurrent.atomic.AtomicLong()

    /** Transfers the Mac confirmed with `have`, for tests and the probe. */
    val delivered = ArrayList<Pair<String, Long>>()

    private var generation = 0
    private var out: Out? = null
    private var inbound: Inbound? = null
    /** The incoming file whose chunks are all in: being hashed, then merged. */
    private var staged: Inbound? = null
    /** Files made for an export, until they are offered or dropped (by the plan's ticket). */
    private val exports = HashMap<ULong, File>()
    private var lastPlanTick = Long.MIN_VALUE

    private fun now() = clock.nowMs().toULong()

    val sending get() = plan.sending()
    val transferring get() = plan.transferOpen()
    val receiving get() = plan.receiving()

    // ---- the connection ----

    fun connect() {
        close()
        generation++
        plan.connected()
    }

    fun close() {
        generation++
        plan.closed()
        out?.let { endTransfer(it.xfer) }
        out = null
        scheduler.file?.close()
        scheduler.file = null
        for (file in exports.values) file.delete()
        exports.clear()
        inbound?.let { discard(it) }
        inbound = null
        staged?.let { discard(it) }
        staged = null
        lastPlanTick = Long.MIN_VALUE
    }

    /** After `welcome`: a clean slate for this connection, then the whole manifest. */
    fun welcome(notes: List<NoteMeta>) {
        connect()
        manifest(notes)
    }

    // ---- this phone's notes ----

    /** The first list of a connection: the whole manifest goes to the Mac. */
    fun manifest(notes: List<NoteMeta>) = run(plan.localNotes(notes, true, true))

    /** The phone's notes changed: what the Mac has not been told goes out, pushed when it can take a push. */
    fun update(notes: List<NoteMeta>) = run(plan.localNotes(notes, true, false))

    fun tick() {
        val now = clock.nowMs()
        out?.let { t ->
            // The last chunk and the end are written: the file is no longer needed, and the Mac's answer is awaited from now.
            if (!t.sent && t.stream.finished) {
                t.sent = true
                plan.transferSent(t.xfer, now.toULong())
                TextTrace.sent(t.id)
                t.stream.close()
                t.file.delete()
            }
        }
        if (now - lastPlanTick >= PLAN_TICK_MS) {
            lastPlanTick = now
            run(plan.tick(now.toULong()))
        }
    }

    // ---- deletes ----

    /** After the manifest: every delete made here, for the Mac to apply. */
    fun sendDeletes() {
        val at = generation
        loop.background {
            val notes = try { source.deletes() } catch (e: Exception) { log("deletes read failed: ${e.javaClass.simpleName}"); return@background }
            loop.post { if (at == generation) run(plan.localDeletes(notes)) }
        }
    }

    /** One delete, right after it is made. */
    fun deleted(note: GoneNote) = run(plan.localDeletes(listOf(note)))

    /** The Mac's `gone`: each is applied, and the ones this phone keeps are answered once. */
    fun onGone(notes: List<GoneNote>) {
        val at = generation
        onMerge {
            val kept = notes.filter { note ->
                try { source.applyDelete(note) == PeerDelete.KEPT } catch (e: Exception) { log("delete id=${note.id} failed: ${e.javaClass.simpleName}"); false }
            }.map { it.id }
            if (kept.isNotEmpty()) loop.post { if (at == generation) scheduler.sendControl(LinkMessage.Kept(kept)) }
        }
    }

    /** The Mac kept notes deleted here: their records are taken back, then each is asked for whole. */
    fun onKept(ids: List<String>) {
        val at = generation
        onMerge {
            val taken = ids.filter { id -> try { source.takeBack(id) } catch (e: Exception) { log("take back id=$id failed: ${e.javaClass.simpleName}"); false } }
            loop.post { if (at == generation) run(plan.askForKept(taken)) }
        }
    }

    /** Runs [block] where Mac files are merged: it may wait for the editor. */
    private fun onMerge(block: () -> Unit) {
        val work = Runnable(block)
        applier?.let { try { it.execute(work) } catch (_: java.util.concurrent.RejectedExecutionException) { } } ?: loop.background(work)
    }

    // ---- from the Mac ----

    fun onNotes(notes: List<NoteMeta>) = run(plan.peerNotes(notes, null))

    fun onWant(ids: List<String>, base: Map<String, Map<String, String>>? = null) {
        onWanted(ids)
        run(plan.peerWant(ids, base))
    }

    fun onHave(id: String, seq: Long, digest: String? = null) = run(plan.peerHave(id, seq, digest))

    fun onFileError(xfer: Long, id: String, reason: String) = run(plan.peerFileError(xfer, id, reason))

    fun onFile(offer: FileOffer) = run(plan.peerFile(offer))

    fun onChunk(message: ByteArray) {
        val t = inbound ?: return
        val chunk = try { Wire.parseFileChunk(message) } catch (e: LinkProtocolException) { return fail(t, "chunk") }
        // The plan judges its order and size; a late chunk of an abandoned transfer is ignored.
        when (val step = plan.incomingChunk(chunk.transfer, chunk.index.toUInt(), chunk.data.size.toUInt())) {
            IncomingStep.Ignore -> return
            is IncomingStep.Refused -> return refused(t, step.actions)
            is IncomingStep.Take -> {}
        }
        if (t.failed) return fail(t, "write")
        val data = chunk.data
        val mine = generation
        backlog.addAndGet(data.size.toLong())
        onFiles {
            try {
                if (!t.failed) { disk.write(t.out, data); t.hash.update(data) }
            } catch (e: java.io.IOException) {
                // A chunk that cannot be written fails the transfer at once, not at the next chunk or the end.
                val first = !t.failed
                t.failed = true
                if (first) loop.post { if (mine == generation) writeFailed(t) }
            } finally {
                backlog.addAndGet(-data.size.toLong())
            }
        }
    }

    fun onFileEnd(xfer: Long) {
        val t = inbound?.takeIf { it.offer.xfer == xfer } ?: return
        when (val step = plan.incomingEnd(xfer)) {
            // The plan holds no such file: nothing will come of what was staged.
            IncomingStep.Ignore -> return refused(t, emptyList())
            is IncomingStep.Refused -> return refused(t, step.actions)
            is IncomingStep.Take -> {}
        }
        inbound = null
        staged = t
        val mine = generation
        // After every chunk of it is written: the files thread runs in order.
        onFiles {
            try { t.out.close() } catch (_: java.io.IOException) { }
            val sha = if (t.failed) null else t.hash.digest().joinToString("") { "%02x".format(it) }
            loop.post {
                if (mine != generation) { t.file.delete(); return@post }
                if (sha == null) writeFailed(t) else hashed(t, sha)
            }
        }
    }

    /** Every byte is written and hashed: the plan says whether the file is the one offered. */
    private fun hashed(t: Inbound, sha: String) {
        if (t.reported) return
        val step = try {
            plan.incomingHashed(t.offer.xfer, sha)
        } catch (e: CoreException) {
            // Out of order: a fault of this adapter's. It must not reach the link thread, which catches only IO and runtime errors.
            log("incoming-order id=${t.offer.id} error=${e.javaClass.simpleName}")
            return fail(t, "order")
        }
        when (step) {
            IncomingStep.Ignore -> refused(t, emptyList())
            is IncomingStep.Refused -> refused(t, step.actions)
            is IncomingStep.Take -> run(step.actions)
        }
    }

    // ---- what the plan asks for ----

    private fun run(actions: List<SyncAction>) {
        for (action in actions) execute(action)
    }

    private fun execute(action: SyncAction) {
        when (action) {
            is SyncAction.Send -> scheduler.sendControl(action.message)
            is SyncAction.Log -> log(action.line)
            is SyncAction.ReadDigests -> readDigests(action)
            is SyncAction.Compare -> compare(action)
            is SyncAction.ReadHeads -> readHeads(action)
            is SyncAction.Export -> export(action)
            is SyncAction.Offer -> offer(action)
            is SyncAction.Discard -> exports.remove(action.ticket)?.delete()
            is SyncAction.EndTransfer -> endTransfer(action.xfer)
            is SyncAction.AcceptFile -> accept(action.offer)
            is SyncAction.Apply -> apply(action)
            is SyncAction.Delivered -> { delivered += action.id to action.seq; onDelivered(action.id, action.seq) }
            // The phone re-announces a refused push itself (the plan has the note); only the Mac needs telling.
            is SyncAction.PushRefused -> Unit
        }
    }

    private fun readDigests(a: SyncAction.ReadDigests) {
        loop.background {
            val digests = try { source.digests(a.ids) } catch (e: Exception) { log("digest read failed: ${e.javaClass.simpleName}"); emptyMap() }
            val trash = if (a.trash) try { source.trash() } catch (e: Exception) { log("trash read failed: ${e.javaClass.simpleName}"); emptyList() } else null
            val read = digests.map { (id, d) -> OwnDigest(id, d.digest, d.ops.toULong()) }
            loop.post { run(plan.digestsRead(a.ticket, read, trash)) }
        }
    }

    /** Which of the Mac's notes differ from the phone's copy, leaving out what was deleted here. */
    private fun compare(a: SyncAction.Compare) {
        loop.background {
            val differing = try {
                val trash = source.trash().toSet()
                val candidates = a.notes.filter { it.digest != null && it.id !in trash }
                val own = source.digests(candidates.map { it.id })
                candidates.filter { own[it.id]?.digest != it.digest }.map { it.id }
            } catch (e: Exception) {
                log("digest read failed: ${e.javaClass.simpleName}")
                emptyList()
            }
            loop.post { run(plan.compared(a.ticket, differing, now())) }
        }
    }

    /**
     * Bluetooth only: no copy of the shown note [id] comes, so the Mac is told how far this phone's own goes (`want` with no copy in answer),
     * and says which strokes have changed since (`strokes_gone`).
     */
    fun tellHeads(id: String) {
        val at = generation
        loop.background {
            val heads = try { source.heads(id).orEmpty() } catch (e: Exception) { log("heads read failed: ${e.javaClass.simpleName}"); return@background }
            val base = if (heads.isEmpty()) null else mapOf(id to heads)
            loop.post { if (at == generation) scheduler.sendControl(LinkMessage.Want(listOf(id), base)) }
        }
    }

    private fun readHeads(a: SyncAction.ReadHeads) {
        loop.background {
            val heads = try { source.heads(a.id) } catch (e: Exception) { log("heads read failed: ${e.javaClass.simpleName}"); null }
            loop.post { run(plan.headsRead(a.ticket, heads?.takeIf { it.isNotEmpty() })) }
        }
    }

    /** Stages a copy of the note, or only what the Mac lacks when it said what it has and a delta is worth it. */
    private fun export(a: SyncAction.Export) {
        TextTrace.sending(a.id)
        val file = File(tempDir, "xfer-${a.ticket}.syncr")
        exports[a.ticket] = file
        loop.background {
            var result: ExportResult = ExportResult.Gone
            try {
                tempDir.mkdirs()
                // Read first: a save during the export makes this older than the file, which is safe, never newer.
                val heads: Map<String, String> = try { source.heads(a.id).orEmpty() } catch (e: Exception) { emptyMap() }
                file.delete() // exportDelta refuses an existing file, like exportCopy
                val delta = a.base?.let { source.exportDelta(a.id, it, file) }?.takeIf { file.isFile }
                if (a.pushed && delta?.operations == 0) {
                    // A push of nothing: the Mac already holds every operation (this note changed only by merging the Mac's own). The newest
                    // IDs alone would not say so: an operation can carry an older ID than one made before it.
                    result = ExportResult.Nothing
                } else {
                    if (delta == null) file.delete()
                    val seq = delta?.seq ?: source.exportCopy(a.id, file)
                    if (seq != null && file.isFile) {
                        val size = file.length()
                        val chunks = (size + SendScheduler.CHUNK_BYTES - 1) / SendScheduler.CHUNK_BYTES
                        result = ExportResult.Ready(seq.toULong(), size.toULong(), sha256(file), chunks.toULong(), delta != null, heads.takeIf { it.isNotEmpty() }, null)
                    }
                }
            } catch (e: Exception) {
                log("export of ${a.id} failed: ${e.javaClass.simpleName}")
                result = ExportResult.Failed(e.javaClass.simpleName)
            }
            val done = result
            loop.post {
                // Only a copy the plan offers is kept; anything else (nothing to send, no such note, a failure) leaves no file.
                if (done !is ExportResult.Ready) exports.remove(a.ticket)?.delete()
                run(plan.exportDone(a.ticket, done, now()))
            }
        }
    }

    private fun offer(a: SyncAction.Offer) {
        val file = exports.remove(a.ticket) ?: return
        val offer = a.offer
        // Small chunks: a pen frame or pointer packet that comes up mid-transfer waits behind one at most (remaining-v1 L.5).
        val stream = FileStream(file, offer.xfer, offer.chunks, disk, SendScheduler.CHUNK_BYTES, files, scheduler.wake)
        scheduler.sendControl(LinkMessage.File(offer))
        scheduler.file = stream
        out = Out(offer.xfer, offer.id, file, stream)
    }

    private fun endTransfer(xfer: Long) {
        val t = out?.takeIf { it.xfer == xfer } ?: return
        out = null
        t.stream.close()
        t.file.delete()
        if (scheduler.file === t.stream) scheduler.file = null
    }

    private fun accept(offer: FileOffer) {
        try {
            tempDir.mkdirs()
            val file = File(tempDir, "in-${offer.xfer}.syncr")
            file.delete()
            inbound = Inbound(offer, file, FileOutputStream(file))
            TextTrace.received(offer.id)
        } catch (e: java.io.IOException) {
            run(plan.incomingFailed(offer.xfer, "staging"))
        }
    }

    private fun apply(a: SyncAction.Apply) {
        val t = staged?.takeIf { it.offer.xfer == a.offer.xfer } ?: return
        staged = null
        val mine = generation
        val id = a.offer.id
        val merge = Runnable {
            // The editor stores typed text several times a second; between a store's staging and its commit a merge is refused.
            // The source waits for the editor's saves before it merges; a store staged just after that still refuses it, so try
            // again, rather than refusing the file and fetching the whole note (which is then refused too, while the phone's own
            // pushes wait).
            var result: CopyOutcome = CopyOutcome.Refused("not run")
            var attempt = 0
            try {
                do {
                    TextTrace.merging(id)
                    result = try {
                        if (t.offer.delta) source.applyDelta(id, t.file) else source.applyCopy(id, t.file)
                    } catch (e: Exception) {
                        CopyOutcome.Refused("${e.javaClass.simpleName}")
                    }
                } while (result is CopyOutcome.Refused && source.editing(id) && ++attempt < SyncReceiver.EDIT_RETRIES && mine == generation)
            } finally {
                t.file.delete()
            }
            val outcome = result
            loop.post {
                if (mine != generation) return@post
                run(plan.applied(a.ticket, resultOf(t.offer, outcome), now()))
            }
        }
        onMerge(merge::run)
    }

    /** What the merge came to, in the plan's terms. */
    private fun resultOf(offer: FileOffer, outcome: CopyOutcome): ApplyResult {
        val id = offer.id
        // Refused because the editor never went quiet: not a delta that fell short. Say busy and fetch nothing more now; a later
        // digest comparison, once typing stops, asks again if the Mac holds something the phone lacks.
        if (outcome is CopyOutcome.Refused && source.editing(id)) return ApplyResult.EditorBusy
        // A delta that fell short (or could not be applied) is never trusted: the whole note is asked for.
        if (offer.delta && (outcome is CopyOutcome.Refused || (outcome as CopyOutcome.Applied).how != "delta")) {
            log("delta-short id=$id outcome=${if (outcome is CopyOutcome.Applied) "${outcome.how} rejected=${outcome.rejected}" else "refused reason=${(outcome as CopyOutcome.Refused).reason.take(80)}"}")
            return ApplyResult.DeltaShort
        }
        return when (outcome) {
            is CopyOutcome.Applied -> {
                TextTrace.applied(id)
                log("copy-${outcome.how} id=$id seq=${outcome.seq} rejected=${outcome.rejected}")
                // Operations of the Mac's that this phone refused stay refused: the same operation set is not worth asking for again.
                ApplyResult.Applied(outcome.seq.toULong(), outcome.digest.digest, outcome.digest.ops.toULong(), outcome.rejected.toUInt(), nothingNew = outcome.rejected > 0)
            }
            is CopyOutcome.Refused -> ApplyResult.Refused("apply: ${outcome.reason}".take(200))
        }
    }

    // ---- incoming file failures ----

    /** This side could not take the file, for [reason]: it goes, and the plan has the Mac told at once. */
    private fun fail(t: Inbound, reason: String) {
        if (drop(t)) run(plan.incomingFailed(t.offer.xfer, reason))
    }

    /** The plan refused the file: it goes, and [actions] tell the Mac. */
    private fun refused(t: Inbound, actions: List<SyncAction>) {
        drop(t)
        run(actions)
    }

    /** Forgets and deletes what was staged of [t]. False when that was done already. */
    private fun drop(t: Inbound): Boolean {
        if (inbound === t) inbound = null
        if (staged === t) staged = null
        if (t.reported) return false
        t.reported = true
        discard(t)
        return true
    }

    private fun writeFailed(t: Inbound) = fail(t, "write")

    /** Closes and deletes the staged file, after any write of it still queued. */
    private fun discard(t: Inbound) {
        t.failed = true
        onFiles {
            try { t.out.close() } catch (_: java.io.IOException) { }
            t.file.delete()
        }
    }

    /** Runs [block] on [files], in order, or right here without it. */
    private fun onFiles(block: () -> Unit) {
        val f = files ?: return block()
        try { f.execute(block) } catch (_: java.util.concurrent.RejectedExecutionException) { } // the client has stopped
    }

    private fun sha256(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        file.inputStream().use { input ->
            val buffer = ByteArray(64 * 1024)
            while (true) {
                val n = input.read(buffer)
                if (n < 0) break
                digest.update(buffer, 0, n)
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
    }

    companion object {
        /** `file_error` reason: a delta fell short; the sender is released and the whole note is asked for separately. */
        const val DELTA_SHORT = "delta short"
        /** The plan's clock work (held-back requests, the answer timeout) needs no finer a pass than this. */
        private const val PLAN_TICK_MS = 250L
    }
}
