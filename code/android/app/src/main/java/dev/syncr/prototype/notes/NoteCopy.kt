package dev.syncr.prototype.notes

import dev.syncr.core.NoteSnapshot
import dev.syncr.core.SampleChannels

/**
 * The phone's copy of a note as the pad draws it: [snapshot], decoded [samples] of live strokes, [modifiedAtMs] for the title
 * band. Holds nothing staged or unsaved, only what the Mac will have too.
 */
class NoteCopy(val snapshot: NoteSnapshot, val samples: Map<String, SampleChannels>, val modifiedAtMs: Long?) {
    val noteId: String get() = snapshot.noteId

    /** Every stroke the copy holds, erased ones too: a stroke the pad wrote is in the copy once its ID is here. */
    val strokeIds: Set<String> = snapshot.strokes.mapTo(HashSet()) { it.id }

    /** The strokes the copy holds that are not erased. Read only when something asks (the pad's eraser). */
    val liveStrokeIds: Set<String> by lazy { snapshot.strokes.filter { !it.tombstone }.mapTo(HashSet()) { it.id } }
}
