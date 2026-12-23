package dev.syncr.prototype.ui

import dev.syncr.prototype.notes.LibraryTask
import dev.syncr.prototype.notes.NoteChange
import dev.syncr.prototype.notes.NotesState

/**
 * A note's save state on this phone. "Confirmed on the Mac" is deliberately not one of them: what the Mac has is the link's
 * to report.
 */
enum class SaveRing { SAVED_ON_PHONE, SAVING, ATTENTION }

data class SaveStatus(val ring: SaveRing, val headline: String)

/** Only a change the core has confirmed and that shows in a snapshot counts as saved: anything still pending is not. */
fun saveStatus(state: NotesState): SaveStatus = when {
    state.unsaved && state.error != null -> SaveStatus(SaveRing.ATTENTION, "Couldn't save. Your writing is still here")
    state.unsaved && state.recoveryExported -> SaveStatus(SaveRing.ATTENTION, "Copy exported. Not saved to the note yet")
    state.unsaved -> SaveStatus(SaveRing.SAVING, "Saving")
    state.atRisk -> SaveStatus(SaveRing.ATTENTION, setAsideHeadline(state.setAside.size))
    else -> SaveStatus(SaveRing.SAVED_ON_PHONE, "Saved on this phone")
}

/** Edits the core refused for good: they are only in memory until exported or discarded. */
internal fun setAsideHeadline(count: Int) = if (count == 1) "One change isn't saved" else "$count changes aren't saved"

/**
 * Human copy for a repository or canvas message. Core diagnostics arrive as `KindName: detail`; the canvas and
 * repository's own messages are reworded here when known. Anything else passes through unchanged, and the raw
 * text stays available to the caller as the detail.
 */
fun friendlyError(raw: String, saving: Boolean): String {
    val kind = Regex("^([A-Za-z]+): ").find(raw)?.groupValues?.get(1) ?: return raw
    val verb = if (saving) "Couldn't save on this phone" else "Couldn't open storage on this phone"
    return when (kind) {
        "PermissionDenied" -> "$verb: Android refused access. Restart the phone and try again."
        "StorageFull" -> "$verb: the phone is full. Free some space and try again."
        "StorageIo" -> "$verb. Try again."
        "NoteLocked" -> "This note is open somewhere else. Close it there and try again."
        "NotFound" -> "Couldn't find this note on the phone. Open it again from the library."
        "ResourceLimit" -> "This note has reached a size limit. Carry on in a new note."
        "Closed" -> "This note was closed before the change finished. Open it and try again."
        else -> if (saving) "Couldn't save on this phone. Try again." else "Something went wrong on this phone. Try again."
    }
}

/** What a failed library action means for the note, in words; null for actions with no special wording. */
fun libraryTaskFailure(task: LibraryTask?): String? = when (task) {
    is LibraryTask.DeleteNote -> "Couldn't delete the note. It's still in your library. Try again."
    is LibraryTask.RestoreNote -> "Couldn't restore the note. It's still under Deleted. Try again."
    is LibraryTask.PurgeNote -> "Couldn't delete the note forever. It's still under Deleted. Try again."
    is LibraryTask.EditNote -> when (val change = task.change) {
        is NoteChange.Archive ->
            if (change.archived) "Couldn't archive the note. Nothing changed." else "Couldn't unarchive the note. Nothing changed."
        else -> null
    }
    else -> null
}
