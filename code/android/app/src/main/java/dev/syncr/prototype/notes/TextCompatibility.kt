package dev.syncr.prototype.notes

import dev.syncr.core.NoteSnapshot

/**
 * Whether the pen's Undo (or Redo) may run: not when the step's dependencies include a text block's head, so handwriting history
 * never changes text, or a batch that mixes text and ink.
 */
internal fun handwritingHistoryAvailable(snapshot: NoteSnapshot, redo: Boolean): Boolean {
    val target = if (redo) snapshot.redoTarget else snapshot.undoTarget
    if (target == null) return false
    val dependencies = if (redo) snapshot.redoDependencies else snapshot.undoDependencies
    return snapshot.textBlocks.none { it.head.operationId in dependencies }
}
