package dev.syncr.prototype.notes

import dev.syncr.core.*
import dev.syncr.prototype.link.IdPool
import java.util.concurrent.Executors

/** Blocking consumer boundary. Only NotesRepository's IO worker may call this. */
interface CoreAdapter {
    fun open(root: String): LibraryAccess
    fun encode(channels: SampleChannels): ByteArray
    fun decode(bytes: ByteArray): SampleChannels
}
interface LibraryAccess {
    fun authorId(): String
    fun listNotes(): List<NoteSummary>
    fun create(request: CreateNoteRequest): Receipt
    fun lookupCreation(id: String): OperationLookup
    fun openNote(id: String): NoteAccess
    fun listNotebooks(): List<NotebookSummary>
    fun createNotebook(name: String)
    fun deleteNotebook(name: String)
    fun renameNotebook(oldName: String, newName: String)
    /** Moves a closed note to Recently deleted (core refuses with NoteLocked while it is open). Idempotent. */
    fun deleteNote(id: String)
    fun listDeletedNotes(): List<DeletedNoteSummary>
    /** Back into the library; idempotent once restored. */
    fun restoreNote(id: String)
    /** Permanent; only for notes in Recently deleted. */
    fun purgeNote(id: String)
    fun purgeDeletedOlderThan(cutoffMs: Long): UInt
    /** Link v1 sync: places a validated copy of a note the library lacks. */
    fun installCopy(path: String): NoteSummary = throw UnsupportedOperationException("sync")
    /** Link v1 sync: rebuilds the CLOSED note as the copy plus this file's own operations that still apply. */
    fun rebaseOntoCopy(noteId: String, path: String): MergeReport = throw UnsupportedOperationException("sync")
    /** Link v1 sync: the operation-set digest of a note that may be closed. */
    fun noteSyncDigest(noteId: String): SyncDigest = throw UnsupportedOperationException("sync")
    /** Delta sync: the newest operation ID per author of a note that may be closed. */
    fun noteSyncHeads(noteId: String): List<AuthorHead> = throw UnsupportedOperationException("sync")
    fun release()
}
interface NoteAccess {
    fun snapshot(): NoteSnapshot
    fun samples(id: String): ByteArray
    fun submit(command: Command): Receipt
    fun lookup(id: String): OperationLookup
    fun changes(cursor: EventCursor): ChangePage
    fun export(path: String): ExportReceipt
    fun syncDigest(): SyncDigest = throw UnsupportedOperationException("sync")
    fun mergeCopy(path: String): MergeReport = throw UnsupportedOperationException("sync")
    fun syncHeads(): List<AuthorHead> = throw UnsupportedOperationException("sync")
    fun exportDelta(heads: List<AuthorHead>, path: String): DeltaReceipt = throw UnsupportedOperationException("sync")
    fun mergeDelta(path: String): DeltaMerge = throw UnsupportedOperationException("sync")
    /** The core's plan for a new page, read from the open note. */
    fun planAddPage(slot: PageSlot, size: PageDims?, operationId: String, sheetId: String): AddPagePlan = throw UnsupportedOperationException("pages")
    /** The core's commands that turn pages and what is on them; empty for a whole turn. */
    fun planRotatePages(sheetIds: List<String>, quarters: Int, operationId: String): List<Command> = throw UnsupportedOperationException("pages")
    /** Fallible durable close THEN reference release. Never release after a failed close. */
    fun closeDurably()
}
class GeneratedCoreAdapter : CoreAdapter {
    override fun encode(channels: SampleChannels) = encodeSamples(channels)
    override fun decode(bytes: ByteArray) = decodeSamples(bytes)
    override fun open(root: String): LibraryAccess = GeneratedLibrary(openLibrary(root))
    private class GeneratedLibrary(private val handle: SyncrLibrary) : LibraryAccess {
        override fun authorId() = handle.authorId()
        override fun listNotes() = handle.listNotes()
        override fun create(request: CreateNoteRequest) = handle.createNote(request)
        override fun lookupCreation(id: String) = handle.lookupCreation(id)
        override fun openNote(id: String): NoteAccess = GeneratedNote(handle.openNote(id))
        override fun listNotebooks() = handle.listNotebooks()
        override fun createNotebook(name: String) = handle.createNotebook(name)
        override fun deleteNotebook(name: String) = handle.deleteNotebook(name)
        override fun renameNotebook(oldName: String, newName: String) = handle.renameNotebook(oldName, newName)
        override fun deleteNote(id: String) = handle.deleteNote(id)
        override fun listDeletedNotes() = handle.listDeletedNotes()
        override fun restoreNote(id: String) = handle.restoreNote(id)
        override fun purgeNote(id: String) = handle.purgeNote(id)
        override fun purgeDeletedOlderThan(cutoffMs: Long) = handle.purgeDeletedOlderThan(cutoffMs)
        override fun installCopy(path: String) = handle.installCopy(path)
        override fun rebaseOntoCopy(noteId: String, path: String) = handle.rebaseOntoCopy(noteId, path)
        override fun noteSyncDigest(noteId: String) = handle.noteSyncDigest(noteId)
        override fun noteSyncHeads(noteId: String) = handle.noteSyncHeads(noteId)
        override fun release() = handle.close()
    }
    private class GeneratedNote(private val handle: Note) : NoteAccess {
        override fun snapshot() = handle.snapshot()
        override fun samples(id: String) = handle.getSamples(id)
        override fun submit(command: Command) = handle.submit(command)
        override fun lookup(id: String) = handle.lookupOperation(id)
        override fun changes(cursor: EventCursor) = handle.changesSince(cursor, 256u)
        override fun export(path: String) = handle.exportCopy(path)
        override fun syncDigest() = handle.syncDigest()
        override fun mergeCopy(path: String) = handle.mergeCopy(path)
        override fun syncHeads() = handle.syncHeads()
        override fun exportDelta(heads: List<AuthorHead>, path: String) = handle.exportDelta(heads, path)
        override fun mergeDelta(path: String) = handle.mergeDelta(path)
        override fun planAddPage(slot: PageSlot, size: PageDims?, operationId: String, sheetId: String) = handle.planAddPage(slot, size, operationId, sheetId)
        override fun planRotatePages(sheetIds: List<String>, quarters: Int, operationId: String) = handle.planRotatePages(sheetIds, quarters, operationId)
        override fun closeDurably() { handle.closeNote(); handle.close() }
    }
}

fun diagnostic(error: Throwable): String {
    // Binding amendment: safe payload is detail, not a hand-written message field.
    val detail = when (error) {
        is CoreException.InvalidInput -> error.detail
        is CoreException.InvalidText -> error.detail
        is CoreException.InvalidTextRange -> error.detail
        is CoreException.DocumentTextExists -> error.detail
        is CoreException.UnsupportedVersion -> error.detail
        is CoreException.NotFound -> error.detail
        is CoreException.PermissionDenied -> error.detail
        is CoreException.StorageFull -> error.detail
        is CoreException.StorageIo -> error.detail
        is CoreException.NoteLocked -> error.detail
        is CoreException.StaleBase -> error.detail
        is CoreException.MissingDependency -> error.detail
        is CoreException.ResourceLimit -> error.detail
        is CoreException.IdCollision -> error.detail
        is CoreException.Closed -> error.detail
        is CoreException.Internal -> error.detail
        else -> "Local operation failed. Retry or export recovery."
    }
    return "${error.javaClass.simpleName}: $detail"
}

/** Core IDs made ahead on a thread of their own, so the UI thread takes one without calling the core. */
internal object ReadyIds {
    private val pool = IdPool(::newId, 32)
    private val worker = Executors.newSingleThreadExecutor { work -> Thread(work, "syncr-ids").apply { isDaemon = true } }

    fun warm() = worker.execute(pool::topUp)

    /** A pool drained faster than it refills (a large paste) makes the rest on the calling thread: an ID touches no storage. */
    fun next(): String = (pool.poll() ?: newId()).also { warm() }
}
