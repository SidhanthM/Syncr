package dev.syncr.prototype.notes

import dev.syncr.core.Affine
import dev.syncr.core.Brush
import dev.syncr.core.Command
import dev.syncr.core.CompanionBody
import dev.syncr.core.CreateNoteRequest
import dev.syncr.core.NoteSnapshot
import dev.syncr.core.NoteSummary
import dev.syncr.core.NotebookSummary
import dev.syncr.core.Receipt
import dev.syncr.core.SampleChannels

/** Disposable rendering data for one stroke, never a document reducer. */
data class InkPreview(val id: String, val sheetId: String, val channels: SampleChannels, val brush: Brush)

/**
 * An edit kept until its durable receipt is in a snapshot. [command] is built once and retried unchanged; codec work runs on
 * the worker, from [preview] for new strokes, [build] for paste/duplicate.
 */
data class PendingEdit(
    val id: String,
    val command: Command?,
    val preview: InkPreview? = null,
    /** Strokes this edit deletes, hidden until the snapshot tombstones them. */
    val hidden: Set<String> = emptySet(),
    val dependencies: List<String> = emptyList(),
    val receipt: Receipt? = null,
    /** Visual overlay of a staged selection edit until its receipt is in a snapshot. */
    val transforms: Map<String, Affine> = emptyMap(),
    val restyles: Map<String, Brush> = emptyMap(),
    /** Sketch records this edit rewrites, drawn in place of the stored ones until a snapshot holds them; null: removed. */
    val sketches: Map<String, CompanionBody.Sketch?> = emptyMap(),
    val build: (() -> Command)? = null,
    /** Submitted as the companion: a sketch it drew. */
    val agent: Boolean = false,
)

/**
 * One selection gesture is one Marks command and undo step. An eraser gesture is several Delete commands sharing
 * [Delete.gesture], undone as one.
 */
sealed interface MarkEdit {
    val ids: Set<String>

    /** Where each sketch with a stroke in [ids] stands on its sheet: an edit to one is written into its record from there. */
    val sketches: Map<String, Pt> get() = emptyMap()

    data class Delete(override val ids: Set<String>, val gesture: String? = null, override val sketches: Map<String, Pt> = emptyMap()) : MarkEdit

    /** Canvas-space [gesture], converted to each sheet's local space before composing with existing ink. */
    data class Transform(override val ids: Set<String>, val gesture: Affine,
        override val sketches: Map<String, Pt> = emptyMap()) : MarkEdit

    /** One change from the Style panel; each mark takes only its own attribute of it. */
    data class Style(override val ids: Set<String>, val change: StyleChange, override val sketches: Map<String, Pt> = emptyMap()) : MarkEdit

    /**
     * Copies of [clip]'s marks moved by [shift] (paste, duplicate) under [newIds] (one per item, in order), on [sheetId] or,
     * if null, their own sheets. One undo step.
     */
    data class Add(val clip: Clip, val shift: Pt, val sheetId: String?, val newIds: List<String>) : MarkEdit {
        override val ids: Set<String> get() = newIds.toSet()
    }
}

/** A metadata change to a CLOSED note from the library, run on the worker: open, submit, durable close. */
sealed interface NoteChange {
    data class Move(val notebook: String?) : NoteChange

    data class Rename(val title: String) : NoteChange

    data class Archive(val archived: Boolean) : NoteChange
}

/** A library action retained until it completes, so Retry repeats exactly the same call. */
sealed interface LibraryTask {
    /** [operationId] is allocated once; [command] is built once from the opened metadata head, then retried as is. */
    data class EditNote(
        val noteId: String,
        val operationId: String,
        val change: NoteChange,
        val command: Command? = null,
    ) : LibraryTask

    /** Core rename is per-note and not atomic; retrying the same call moves the remainder. */
    data class RenameNotebook(val oldName: String, val newName: String) : LibraryTask

    /** Deletes a closed note for good. The core call is idempotent, so a retry is the same call. */
    data class DeleteNote(val noteId: String) : LibraryTask

    /** Its notes move to the Inbox, then the name goes; a retry moves the remainder. */
    data class DeleteNotebook(val name: String) : LibraryTask
}

/** A note with fixed pages, which the app no longer opens. */
data class RefusedNote(val noteId: String, val title: String)

/** Set beside an error that signing in puts right. A new one each time, so whatever replaces the message drops it ([CoreSession.update]). */
class SignInOffer

data class NotesState(
    val notes: List<NoteSummary> = emptyList(),
    val notebooks: List<NotebookSummary> = emptyList(),
    /** Notes the Mac kept although they were deleted here; each card says so until opened or put away. */
    val kept: Set<String> = emptySet(),
    val thumbnails: Map<String, Thumbnail> = emptyMap(),
    val libraryTask: LibraryTask? = null,
    val snapshot: NoteSnapshot? = null,
    val samples: Map<String, SampleChannels> = emptyMap(),
    val pending: List<PendingEdit> = emptyList(),
    val creation: CreateNoteRequest? = null,
    /** Edits the core refused for good, taken out of the queue so later writing saves; kept for the recovery export. */
    val setAside: List<Command> = emptyList(),
    /** A requested note refused for having fixed pages; shown as a message. */
    val refused: RefusedNote? = null,
    val authorId: String? = null,
    val busy: Boolean = false,
    val closing: Boolean = false,
    val error: String? = null,
    val signIn: SignInOffer? = null,
    val recoveryExported: Boolean = false,
) {
    val unsaved get() = pending.isNotEmpty() || creation != null

    /** Unsaved, or set aside and not yet exported: leaving the note would lose it. */
    val atRisk get() = unsaved || setAside.isNotEmpty()
}

/** Everything needed to recover unsaved work by hand; see [writeRecovery]. */
data class RecoveryData(
    val noteId: String?,
    val authorId: String,
    val creation: CreateNoteRequest?,
    val commands: List<Command>,
    val backup: ByteArray? = null,
)
