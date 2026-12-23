package dev.syncr.prototype.ui

import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.syncr.core.NoteKind
import dev.syncr.prototype.notes.NotesState
import dev.syncr.prototype.ui.theme.Space
import dev.syncr.prototype.ui.theme.Syncr

class MoreActions(
    val onDismiss: () -> Unit,
    val onRename: () -> Unit,
    val onMove: () -> Unit,
    val onExport: () -> Unit,
    val onPointer: () -> Unit,
    val onFit: () -> Unit,
    val onLibrary: () -> Unit,
    val onArchive: (Boolean) -> Unit,
    val onDelete: () -> Unit,
    val onZoom: (Boolean) -> Unit = {},
    val zoomPercent: () -> Int = { 100 },
    /** Read mode (a Note only): nothing can be changed by pen or finger; kept per note on this device. */
    val reading: Boolean = false,
    val onReading: (Boolean) -> Unit = {},
)

/**
 * "More" (the bar's last button): the note, what you can do with it, and the modes. Its save state shows only while
 * something is being saved or is wrong.
 */
@Composable
fun MoreSheet(state: NotesState, actions: MoreActions) {
    val c = Syncr.colors
    val snapshot = state.snapshot ?: return
    val status = saveStatus(state)
    val editable = !state.unsaved && !state.busy && !actions.reading
    SyncrSheet(actions.onDismiss) {
        Text(snapshot.title, style = Syncr.type.subheading, color = c.ink,
            maxLines = 3, overflow = TextOverflow.Ellipsis, modifier = Modifier.semantics { heading() })
        val created = ulidMillis(snapshot.noteId)?.let { " · Created ${displayDate(it)}" } ?: ""
        Text("${snapshot.notebook ?: "Inbox"}${if (snapshot.archived) " · Archived" else ""}$created",
            style = Syncr.type.caption, color = c.muted)

        if (status.ring != SaveRing.SAVED_ON_PHONE) Row(Modifier.padding(top = Space.l), verticalAlignment = Alignment.CenterVertically) {
            if (status.ring == SaveRing.ATTENTION) {
                SyncrIcon(PenArtData.ATTENTION, c.attention, size = 20.dp)
                Spacer(Modifier.width(Space.s))
            }
            Text(status.headline, style = Syncr.type.body, color = c.ink)
        }
        state.error?.let { Text(friendlyError(it, saving = state.unsaved), style = Syncr.type.caption, color = c.ink, modifier = Modifier.padding(top = Space.xs)) }
        if (state.unsaved) MenuRow("Export a copy", "Keep what isn't saved in a file", !state.busy,
            icon = PenArtData.SHARE, onClick = actions.onExport)

        Hairline(Modifier.padding(top = Space.l, bottom = Space.s))
        if (snapshot.kind == NoteKind.NOTE) {
            if (actions.reading) MenuRow("Edit this note", "Reading view is on", icon = PenArtData.FOUNTAIN) { actions.onReading(false) }
            else MenuRow("Reading view", "The pen only scrolls and zooms", icon = PenArtData.EYE) { actions.onReading(true) }
            ZoomRow(actions)
        }
        MenuRow("Fit page to screen", icon = PenArtData.FIT, onClick = actions.onFit)
        MenuRow("Move to notebook…", enabled = editable, icon = PenArtData.MOVE, onClick = actions.onMove)
        MenuRow("Rename…", enabled = editable, icon = PenArtData.RENAME, onClick = actions.onRename)
        if (snapshot.archived) MenuRow("Unarchive", "Back with your other notes", editable,
            icon = PenArtData.RESTORE) { actions.onArchive(false) }
        else MenuRow("Archive", "Out of the way, under Archived", editable, icon = PenArtData.ARCHIVE) { actions.onArchive(true) }
        // Leaving goes through the unsaved-changes guard first; the library then offers Undo.
        MenuRow("Delete", "Kept for 30 days under Deleted", !state.busy, icon = PenArtData.BIN,
            tone = ActionTone.DESTRUCTIVE, onClick = actions.onDelete)

        Hairline(Modifier.padding(vertical = Space.s))
        MenuRow("Tablet mode", "Write into the note open on your Mac",
            !state.busy, icon = PenArtData.TABLET, onClick = actions.onPointer)
        MenuRow("Back to library", null, !state.busy, icon = PenArtData.BACK, onClick = actions.onLibrary)
    }
}

/** The zoom buttons and the percentage. */
@Composable
private fun ZoomRow(actions: MoreActions) {
    val c = Syncr.colors
    var percent by androidx.compose.runtime.remember { androidx.compose.runtime.mutableIntStateOf(actions.zoomPercent()) }
    Row(Modifier.padding(top = Space.xs), verticalAlignment = Alignment.CenterVertically) {
        Text("Zoom", style = Syncr.type.body, color = c.ink, modifier = Modifier.weight(1f))
        IconAction(PenArtData.MINUS, "Zoom out", { actions.onZoom(false); percent = actions.zoomPercent() })
        Text("$percent%", style = Syncr.type.label, color = c.ink, modifier = Modifier.width(64.dp), textAlign = androidx.compose.ui.text.style.TextAlign.Center)
        IconAction(PenArtData.PLUS, "Zoom in", { actions.onZoom(true); percent = actions.zoomPercent() })
    }
}
