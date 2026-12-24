package dev.syncr.prototype.notes

import dev.syncr.core.Command
import dev.syncr.core.CommandBody
import dev.syncr.core.CoreException
import dev.syncr.core.MarkMutation
import dev.syncr.core.OperationLookup
import java.io.File

/**
 * Delivers retained work to the core and exports it for recovery. Every command is prepared once
 * and then retried or exported unchanged, with the same IDs. A lost reply is resolved by lookup,
 * never by a second submit. Worker only.
 */
internal class DraftQueue(
    private val session: CoreSession,
    private val core: CoreAdapter,
    private val editor: OpenNoteEditor,
    private val newId: () -> String,
    private val homing: InkHoming,
) {
    /** Creates the pending note, if any, then opens it. */
    fun submitCreation() {
        val request = session.current.creation ?: return
        val library = session.library()
        if (library.lookupCreation(request.operationId) !is OperationLookup.Committed) library.create(request)
        // Creation is durable even if the following open or refresh fails.
        session.update { it.copy(creation = null) }
        session.reloadLibrary()
        if (session.note == null) session.openNote(request.noteId)
        editor.refresh()
    }

    /**
     * Submits pending edits in order. A retryable failure stops the queue, so later edits wait behind it. An edit the core
     * refuses for good is taken out with what depends on it ([setAside]), so the rest still saves.
     */
    fun submitPending() {
        val handle = session.note ?: return
        var notice: String? = null
        try {
            while (session.current.pending.isNotEmpty()) {
                val draft = session.current.pending.first()
                // A stroke the codec rejects stays, raw, at the head: it is no refusal of an edit and has no command to keep.
                val command = prepare(draft)
                try {
                    val receipt = draft.receipt ?: when (val lookup = handle.lookup(command.operationId)) {
                        is OperationLookup.Committed -> lookup.receipt
                        is OperationLookup.NotRecorded -> {
                            if (!draft.agent) homing.beforeSubmit(handle, command)
                            if (draft.agent) handle.submitAgent(command) else handle.submit(command)
                        }
                    }
                    session.update { state ->
                        state.copy(pending = state.pending.map { if (it.id == draft.id) it.copy(receipt = receipt) else it })
                    }
                } catch (e: CoreException) {
                    if (draft.receipt != null || !e.refusesEdit()) throw e
                    notice = setAside(draft)
                }
                // The overlay goes only once the receipt is represented in a snapshot. Ink gets its home in between, so the view hears once.
                val gesture = editor.gestureOf(draft.id)
                val more = gesture != null && session.current.pending.getOrNull(1)?.let { editor.gestureOf(it.id) } == gesture
                editor.refresh { note, samples -> homing.after(handle, note, samples, command, more) }
            }
        } finally {
            // After the last refresh, which clears the error of a queue that is now empty.
            notice?.let { text -> session.update { it.copy(error = text) } }
        }
    }

    /** Takes [refused] and every later edit that names it out of the queue; returns what to tell the owner. */
    private fun setAside(refused: PendingEdit): String {
        val gone = mutableSetOf(refused.id)
        val taken = mutableListOf(refused)
        for (edit in session.current.pending.dropWhile { it.id != refused.id }.drop(1)) {
            val names = edit.command?.let { it.dependencies + listOfNotNull((it.body as? CommandBody.Undo)?.targetOperationId,
                (it.body as? CommandBody.Redo)?.targetOperationId) } ?: edit.dependencies
            if (names.any { it in gone }) { gone += edit.id; taken += edit }
        }
        // An undo or redo has nothing to recover; every other edit is kept for the export.
        val kept = taken.filter { it.command?.body !is CommandBody.Undo && it.command?.body !is CommandBody.Redo }
            .mapNotNull { edit -> try { prepare(edit) } catch (_: CoreException) { null } }
        session.update { state ->
            state.copy(pending = state.pending.filterNot { it.id in gone }, setAside = state.setAside + kept)
        }
        return when {
            refused.command?.body is CommandBody.Undo -> "Could not undo that. Nothing changed."
            refused.command?.body is CommandBody.Redo -> "Could not redo that. Nothing changed."
            kept.isEmpty() -> "One change could not be saved and was dropped. Everything after it is saved."
            else -> "One change couldn't be saved, so it was set aside. Everything after it is saved. Export a copy to keep it."
        }
    }

    /** Destination write and close must finish successfully before closure is authorized. */
    fun exportRecovery(write: (RecoveryData) -> Unit) {
        val before = session.current
        val commands = before.pending.map(::prepare) + before.setAside
        val data = RecoveryData(
            noteId = before.snapshot?.noteId ?: before.creation?.noteId,
            authorId = before.authorId ?: session.library().authorId(),
            creation = before.creation,
            commands = commands,
        )
        write(data.copy(backup = coreBackup()))
        session.update { state ->
            val unchanged = state.pending.map { it.id } == before.pending.map { it.id } && state.creation == before.creation &&
                state.setAside == before.setAside
            state.copy(
                recoveryExported = unchanged,
                setAside = if (unchanged) emptyList() else state.setAside,
                error = if (unchanged) null else "Copy exported, but you've written more since. Export again before leaving.",
            )
        }
    }

    /** Builds a deferred command once, including when export precedes the first submit, and retains it. */
    private fun prepare(draft: PendingEdit): Command {
        draft.command?.let { return it }
        val prepared = draft.build?.invoke() ?: draft.preview!!.let { preview ->
            val stroke = MarkMutation.AddStroke(preview.id, preview.sheetId, core.encode(preview.channels), preview.brush)
            Command(draft.id, draft.dependencies, CommandBody.Marks(listOf(stroke)))
        }
        session.update { state ->
            state.copy(pending = state.pending.map { if (it.id == draft.id) it.copy(command = prepared) else it })
        }
        return prepared
    }

    /** The core's own export of the open note, or null. Staged next to, never inside, the library. */
    private fun coreBackup(): ByteArray? {
        // A crash must not leave a backup inside the library, where it could appear as a duplicate note.
        val file = File(File(session.root).parentFile, "syncr-recovery-${newId()}.syncr")
        return try {
            session.note?.export(file.absolutePath)
            if (file.exists()) file.readBytes() else null
        } catch (_: Exception) {
            null // The commands alone still recover the work.
        } finally {
            file.delete()
        }
    }
}

/** The core refused this edit for good, and resending it cannot change that. Storage, lock and other failures are not this. */
private fun CoreException.refusesEdit() = when (this) {
    is CoreException.InvalidInput -> !retryable
    is CoreException.StaleBase -> !retryable
    is CoreException.MissingDependency -> !retryable
    is CoreException.ResourceLimit -> !retryable
    is CoreException.IdCollision -> !retryable
    is CoreException.InvalidText -> !retryable
    is CoreException.InvalidTextRange -> !retryable
    is CoreException.DocumentTextExists -> !retryable
    is CoreException.NotFound -> !retryable
    else -> false
}
