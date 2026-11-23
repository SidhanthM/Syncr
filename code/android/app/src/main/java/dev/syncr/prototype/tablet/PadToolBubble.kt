package dev.syncr.prototype.tablet

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.waitForUpOrCancellation
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import dev.syncr.prototype.ui.SharedTools
import dev.syncr.prototype.ui.ToolBubble
import dev.syncr.prototype.ui.theme.Radius
import dev.syncr.prototype.ui.theme.Space
import dev.syncr.prototype.ui.theme.Syncr
import dev.syncr.prototype.ui.theme.TouchTarget
import dev.syncr.prototype.ui.theme.floatingSurface

/** What the pad's own bar items do: Undo and Redo go to the Mac; the rest is what More held before. */
class PadToolActions(
    val undo: () -> Unit,
    val redo: () -> Unit,
    val more: () -> Unit,
    val closeMore: () -> Unit,
    val bubble: TabletBubbleActions,
)

/**
 * The pad's bubble when the connection carries `tools` (tablet-tools-v1 P.1): the note editor's own tool bar ([ToolBubble]), with the
 * link's state on its ring. The tool choice is [SharedTools], the same as in a note, so a choice here is the tool in the notes
 * afterwards. While the bar or its options are open a scrim takes every touch, so nothing reaches the pad (the activity also turns
 * pad input off); a touch on it folds the bar.
 */
@Composable
fun PadToolBubble(state: TabletUiState, moreOpen: Boolean, actions: PadToolActions) {
    val tools by SharedTools.state.collectAsState()
    val open = tools.barOpen || tools.optionsOpen
    BackHandler(moreOpen) { actions.closeMore() }
    BackHandler(open && !moreOpen) { SharedTools.set(tools.folded()) }
    if (open || moreOpen) Box(Modifier.fillMaxSize().pointerInput(moreOpen) {
        awaitEachGesture {
            awaitFirstDown(requireUnconsumed = false).consume()
            waitForUpOrCancellation()?.consume()
            if (moreOpen) actions.closeMore() else SharedTools.update { it.folded() }
        }
    })
    ToolBubble(tools, canUndo = true, canRedo = true, headline = state.caption, ring = state.link.ring(),
        onTools = SharedTools::set, onUndo = actions.undo, onRedo = actions.redo,
        onMore = { SharedTools.update { it.folded() }; actions.more() }, temporaryEraser = false, onType = {})
    if (moreOpen) PadMore(state, actions.bubble)
}

/** More on the pad: what the pad's own bar held before the tool bar took its place. */
@Composable
private fun PadMore(state: TabletUiState, actions: TabletBubbleActions) {
    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
        Column(Modifier.width(280.dp).floatingSurface(Radius.card).padding(vertical = Space.s)
            .pointerInput(Unit) { awaitEachGesture { awaitFirstDown(requireUnconsumed = false).consume(); waitForUpOrCancellation()?.consume() } },
            verticalArrangement = Arrangement.spacedBy(0.dp)) {
            MoreRow("Input", if (state.trackpad) "Trackpad" else "Pen", "Switch between pen tablet and finger trackpad", actions.toggleTrackpad)
            if (!state.trackpad) MoreRow("Mode", if (state.streamRead) "Read" else "Edit",
                if (state.streamRead) "The pad shows the Mac's view and scrolls it. Switch to Edit" else "The pad writes into the Mac's note. Switch to Read", actions.toggleRead)
            if (!state.trackpad) MoreRow("View", if (state.streamLocal) "Local" else "Whole view",
                if (state.streamLocal) "The pad writes inside a frame on the Mac's page. Switch to the whole view" else "The pad covers the Mac's whole view. Switch to Local", actions.toggleLocal)
            MoreRow(null, "Settings", "Tablet settings", actions.settings)
            MoreRow(null, "Leave", "Leave Tablet mode", actions.leave)
        }
    }
}

@Composable
private fun MoreRow(label: String?, value: String, description: String, onClick: () -> Unit) {
    val c = Syncr.colors
    Row(Modifier.fillMaxWidth().heightIn(min = TouchTarget).combinedClickable(role = Role.Button, onClick = onClick)
        .semantics { contentDescription = description }.padding(horizontal = Space.l),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.SpaceBetween) {
        Text(label ?: value, style = Syncr.type.label, color = if (label == null) c.ink else c.muted, maxLines = 1)
        if (label != null) Text(value, style = Syncr.type.label, color = c.ink, maxLines = 1)
    }
}

private fun Modifier.fillMaxWidth(): Modifier = this.then(Modifier.fillMaxWidth())
