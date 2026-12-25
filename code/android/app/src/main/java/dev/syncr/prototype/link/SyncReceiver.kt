package dev.syncr.prototype.link

import dev.syncr.core.FileOffer
import dev.syncr.core.SyncMemory
import java.io.File

/**
 * The receiving half of note sync from Mac to phone, on the link thread except [LinkLoop.background]. It fetches one note at a
 * time, checks the size and SHA-256, and stops the reader while [backlog] is over [MAX_BACKLOG]. The same note and set is
 * fetched at most `bounceLimit` times a minute.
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
     * These are the bytes of an incoming note that were read from the socket but are not yet on disk. Any thread may read
     * this.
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

    /** Standing alone (tests): a new connection. [SyncEngine.welcome] does this for the pair. */
    fun onWelcome() = engine.connect()

    /** `notes` from the Mac. */
    fun onNotes(notes: List<NoteMeta>) = engine.onNotes(notes)

    fun onFile(offer: FileOffer) = engine.onFile(offer)

    fun onChunk(message: ByteArray) = engine.onChunk(message)

    fun onFileEnd(xfer: Long) = engine.onFileEnd(xfer)

    companion object {
        /** How often a Mac file refused while the editor still had a change to store is tried again. */
        const val EDIT_RETRIES = 5
        /** Chunks the disk may be behind before the reader stops reading (and TCP tells the Mac to slow down). */
        val MAX_BACKLOG = LINK_TIMINGS.receiveBacklogBytes.toLong()
    }
}
