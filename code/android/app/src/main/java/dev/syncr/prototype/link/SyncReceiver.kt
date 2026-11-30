package dev.syncr.prototype.link

import dev.syncr.core.FileOffer
import dev.syncr.core.SyncMemory
import java.io.File

/**
 * Mac to phone note sync (sync-v1.md): the phone's other half of the one engine ([SyncEngine], an adapter over the core's plan).
 * Link thread only, except [LinkLoop.background] blocks.
 *
 * - `notes` from the Mac: ask (`want`) for every note the phone lacks or holds a different operation set of, unless it is in
 *   the phone's Recently deleted or its copy gained nothing before.
 * - `file`, chunks, `file_end`: one transfer at a time, to a temp file; size and SHA-256 are checked; then the core installs,
 *   merges or rebases (off the link thread) and the phone answers `have` with its own digest. Chunks are written and hashed
 *   on `files` (remaining-v1 L.5): the link thread only checks their order and size, so a slow disk never holds up a pen
 *   frame; [backlog] counts the bytes still to write, and the reader stops reading while it is over [MAX_BACKLOG].
 * - `have` from the Mac: if its digest differs from the phone's, ask for the note (see [SyncSender.onHave]).
 * - The same note and operation set is fetched only so many times a minute (the core's `bounceLimit`); a held-back request
 *   is retried when a slot frees.
 */
class SyncReceiver internal constructor(private val engine: SyncEngine) {
    constructor(
        source: NoteSource,
        scheduler: SendScheduler,
        loop: LinkLoop,
        clock: Clock,
        tempDir: File,
        log: (String) -> Unit = {},
        disk: BulkDisk = BulkDisk.REAL,
        /** Where chunks are written and hashed; null writes them on the link thread (tests). */
        files: java.util.concurrent.Executor? = null,
        /** Where Mac files are merged; null uses [LinkLoop.background]. Its own thread, so a merge waiting for the editor never holds up the phone's pushes. */
        applier: java.util.concurrent.Executor? = null,
        memory: SyncMemory = SyncMemory(),
    ) : this(SyncEngine(source, scheduler, loop, clock, tempDir, log, { _, _ -> }, {}, disk, files, applier, memory))

    /** Bytes of chunks handed to the files thread and not yet written. */
    val backlog get() = engine.backlog

    /**
     * Bytes of an incoming note read from the socket and not yet on disk: waiting for the link thread, or for the files thread. The
     * reader's hold and the watchdog's excuse for it go by this, so neither depends on how fast the link thread takes chunks. Any thread.
     */
    val unwritten get() = engine.posted.get() + engine.backlog.get()

    /** The reader thread, around its post of a chunk message to the link thread. */
    fun posting(bytes: Int) { engine.posted.addAndGet(bytes.toLong()) }

    /** The link thread, once it has taken that message (what it queued for the disk is in [backlog] by then). */
    fun taken(bytes: Int) { engine.posted.addAndGet(-bytes.toLong()) }

    /** A Mac file is arriving, being checked or being merged. */
    val busy get() = engine.receiving

    /** A file is arriving, being checked or being merged (read by the watchdog thread). */
    val receiving get() = engine.receiving

    /** Standing alone (tests): a connection at link v1 or v0, with what the Mac understands. [SyncSender.onWelcome] does this for the pair. */
    fun onWelcome(v1: Boolean, delta: Boolean = false, push: Boolean = false) = engine.connect(v1, delta, push)

    /** `notes` from the Mac. */
    fun onNotes(notes: List<NoteMeta>) = engine.onNotes(notes)

    fun onFile(offer: FileOffer) = engine.onFile(offer)

    fun onChunk(message: ByteArray) = engine.onChunk(message)

    fun onFileEnd(xfer: Long) = engine.onFileEnd(xfer)

    companion object {
        /** How long a Mac file waits for the editor to store what it has staged, and how often it tries again if refused. */
        const val EDIT_WAIT_MS = 3_000L
        const val EDIT_RETRIES = 5
        /** Chunks the disk may be behind before the reader stops reading (and TCP tells the Mac to slow down). */
        val MAX_BACKLOG = LINK_TIMINGS.receiveBacklogBytes.toLong()
    }
}
