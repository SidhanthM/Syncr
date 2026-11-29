package dev.syncr.prototype.notes

import dev.syncr.core.NoteSnapshot
import dev.syncr.core.SampleChannels

/**
 * The phone's own copy of a note as the pad draws it: the core's [snapshot], the decoded [samples] of each live stroke, and when the
 * note was last modified here ([modifiedAtMs], for the title band). Nothing staged and nothing unsaved is in it: it is what sync (or an
 * earlier save) put in the note, which is what the Mac will have too.
 */
class NoteCopy(val snapshot: NoteSnapshot, val samples: Map<String, SampleChannels>, val modifiedAtMs: Long?) {
    val noteId: String get() = snapshot.noteId

    /** Every stroke the copy holds, erased ones too: a stroke the pad wrote is in the copy once its ID is here. */
    val strokeIds: Set<String> = snapshot.strokes.mapTo(HashSet()) { it.id }

    /** The strokes the copy holds that are not erased. Read only when something asks (the pad's eraser). */
    val liveStrokeIds: Set<String> by lazy { snapshot.strokes.filter { !it.tombstone }.mapTo(HashSet()) { it.id } }
}
