package dev.syncr.prototype.tablet

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.waitForUpOrCancellation
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.unit.dp
import dev.syncr.prototype.ui.BubbleHost
import dev.syncr.prototype.ui.BubbleSpot
import dev.syncr.prototype.ui.Chip
import dev.syncr.prototype.ui.MenuRow
import dev.syncr.prototype.ui.SharedTools
import dev.syncr.prototype.ui.SyncrIcons
import dev.syncr.prototype.ui.ToolBubble
import dev.syncr.prototype.ui.theme.Radius
import dev.syncr.prototype.ui.theme.Space
import dev.syncr.prototype.ui.theme.Syncr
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
 * afterwards. It rests at a place of its own, first in the pad's margin where the old pad bubble docked, so it never has to sit on the
 * writing area. While the bar or its options are open a scrim takes every touch, so nothing reaches the pad (the activity also turns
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
    BoxWithConstraints(Modifier.fillMaxSize()) {
        val home = state.area?.let { padDock(it, constraints.maxWidth.toFloat()) }
        // The pad cannot know the Mac's history, so its Undo and Redo are always offered.
        ToolBubble(tools, SharedTools::set, BubbleHost(state.caption, state.link.ring(), canUndo = true, canRedo = true,
            onUndo = actions.undo, onRedo = actions.redo, onMore = { SharedTools.update { it.folded() }; actions.more() }, spot = BubbleSpot.Pad(home)))
    }
    if (moreOpen) PadMore(state, actions.bubble)
}

/** More on the pad: what the pad's own bar held before the tool bar took its place, as the app's chips and rows. */
@Composable
private fun PadMore(state: TabletUiState, actions: TabletBubbleActions) {
    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
        Column(Modifier.width(320.dp).floatingSurface(Radius.card).padding(horizontal = Space.l, vertical = Space.s)
            .pointerInput(Unit) { awaitEachGesture { awaitFirstDown(requireUnconsumed = false).consume(); waitForUpOrCancellation()?.consume() } }) {
            Choice("Input", "Pen", "Trackpad", second = state.trackpad, "Switch between pen tablet and finger trackpad", actions.toggleTrackpad)
            if (!state.trackpad) {
                Choice("Mode", "Edit", "Read", second = state.streamRead,
                    if (state.streamRead) "The pad shows the Mac's view and scrolls it. Switch to Edit" else "The pad writes into the Mac's note. Switch to Read", actions.toggleRead)
                Choice("View", "Whole view", "Local", second = state.streamLocal,
                    if (state.streamLocal) "The pad writes inside a frame on the Mac's page. Switch to the whole view" else "The pad covers the Mac's whole view. Switch to Local", actions.toggleLocal)
            }
            MenuRow("Settings", icon = SyncrIcons.Settings, onClick = actions.settings)
            MenuRow("Leave Tablet mode", onClick = actions.leave)
        }
    }
}

/** One of the pad's two-way switches: its name, then both values as chips, the current one filled; either chip flips it. */
@Composable
private fun Choice(label: String, first: String, secondLabel: String, second: Boolean, description: String, flip: () -> Unit) {
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Space.s)) {
        Text(label, style = Syncr.type.label, color = Syncr.colors.muted, maxLines = 1, modifier = Modifier.weight(1f))
        Chip(first, selected = !second, description = description) { if (second) flip() }
        Chip(secondLabel, selected = second, description = description) { if (!second) flip() }
    }
}
