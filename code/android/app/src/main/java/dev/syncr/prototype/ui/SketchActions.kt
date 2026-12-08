package dev.syncr.prototype.ui

import androidx.compose.foundation.layout.Row
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState

/** The quiet controls of a sketch, from a tap on its caption: replay and remove, or stop while it is being drawn. */
@Composable
internal fun SketchActions(vm: NotesViewModel, noteId: String, id: String, dismiss: () -> Unit) {
    val repo = vm.repository
    val live = repo.sketch.collectAsState().value
    val drawing = live != null && live.key == id
    // The one being drawn has no stored ID yet: once it is stored (or gone) this has nothing to act on.
    val stored = repo.state.collectAsState().value.snapshot?.companionItems.orEmpty().any { it.id == id && !it.tombstone }
    if (!drawing && !stored) { LaunchedEffect(id) { dismiss() }; return }
    SyncrDialog(onDismiss = dismiss, title = "Sketch", confirm = { TextAction("Close", dismiss) }) {
        Row {
            if (drawing) TextAction("Stop drawing", { repo.cancelSketch(); dismiss() }, tone = ActionTone.DESTRUCTIVE)
            else {
                TextAction("Replay", { repo.replaySketch(id); dismiss() })
                TextAction("Remove", { vm.run { repo.removeSketch(noteId, id) }; dismiss() }, tone = ActionTone.DESTRUCTIVE)
            }
        }
    }
}
