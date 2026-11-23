package dev.syncr.prototype.link

import dev.syncr.core.SyncMemory
import java.io.File

/**
 * Phone to Mac note sync (wifi-link-v0 §3.3): the phone's half of the one engine ([SyncEngine], an adapter over the core's plan).
 * Link thread only, except [LinkLoop.background] blocks.
 *
 * - After `welcome`: every non-deleted note, as `notes` messages.
 * - A changed note is told to the Mac at once (latency-v1 T.3), when its digest differs from the last one told. A Mac that takes
 *   pushes and is known to hold everything older gets just the new operations as a delta nobody asked for; any other Mac gets a
 *   `notes` announcement and asks.
 * - On `want`: `export_copy` into [tempDir] off the link thread, SHA-256, then `file`, chunks, `file_end`, one transfer at
 *   a time; the temp file is deleted once sent. `have` completes it; `file_error` retries once per connection.
 */
class SyncSender internal constructor(private val engine: SyncEngine) {
    constructor(
        source: NoteSource,
        scheduler: SendScheduler,
        loop: LinkLoop,
        clock: Clock,
        tempDir: File,
        log: (String) -> Unit = {},
        /** Told when the Mac confirms a note with `have`; the probe and tests watch it. */
        onDelivered: (id: String, seq: Long) -> Unit = { _, _ -> },
        /** Told when the Mac asks for notes. */
        onWanted: (List<String>) -> Unit = {},
        /** Told when a transfer starts: the note, the bytes of its file and whether it is a delta. */
        onSent: (id: String, bytes: Long, delta: Boolean) -> Unit = { _, _, _ -> },
        disk: BulkDisk = BulkDisk.REAL,
        /** Where transfer files are read and written, off the link thread; null does it on the caller's thread (tests). */
        files: java.util.concurrent.Executor? = null,
        /** Where Mac files are merged into the library (see [SyncReceiver]); null uses [LinkLoop.background]. */
        applier: java.util.concurrent.Executor? = null,
        /** What outlives a connection: the operation sets whose copy gained nothing. Shared by the clients of one app run. */
        memory: SyncMemory = SyncMemory(),
        onApplied: (id: String, outcome: CopyOutcome) -> Unit = { _, _ -> },
    ) : this(SyncEngine(source, scheduler, loop, clock, tempDir, log, onApplied, onDelivered, onWanted, onSent, disk, files, applier, memory))

    /** Mac to phone sync; the session routes the Mac's `notes`, `file`, chunks and `file_end` to it. */
    val receiver = SyncReceiver(engine)

    /** Transfers the Mac confirmed with `have`, for tests and the probe. */
    val delivered get() = engine.delivered

    /** A note is being exported or sent, or waits for the Mac's answer. */
    val busy get() = engine.sending

    /** A note is on the wire or waiting for the Mac's answer (read by the watchdog thread). */
    val transferring get() = engine.transferring

    /** After `welcome`: a clean slate for this connection, then the whole manifest. */
    fun onWelcome(notes: List<NoteMeta>, open: String?, version: Int = 0, delta: Boolean = false, push: Boolean = false) {
        engine.connect(version >= 1, delta, push)
        engine.manifest(notes)
    }

    /** The connection ended: abandon the transfer and its temp file. */
    fun onClosed() = engine.close()

    /** The phone's notes changed. [open] is the note on screen. Every changed note goes out at once. */
    fun update(notes: List<NoteMeta>, open: String?) = engine.update(notes)

    /** Called often: the plan's clock (held-back requests, the answer timeout) and the transfer's end. */
    fun tick() = engine.tick()

    fun onWant(ids: List<String>, base: Map<String, Map<String, String>>? = null) = engine.onWant(ids, base)

    fun onHave(id: String, seq: Long, digest: String? = null) = engine.onHave(id, seq, digest)

    fun onFileError(xfer: Long, id: String, reason: String) = engine.onFileError(xfer, id, reason)

    companion object {
        /** `file_error` reason: a delta fell short; the sender is released and the whole note is asked for separately. */
        const val DELTA_SHORT = "delta short"
        /** No answer after the last chunk: the core's one number for both sides. */
        val ACK_TIMEOUT_MS = LINK_TIMINGS.answerTimeoutMs.toLong()
    }
}
