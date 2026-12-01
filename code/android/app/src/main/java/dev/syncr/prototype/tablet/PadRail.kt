package dev.syncr.prototype.tablet

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.waitForUpOrCancellation
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.shape.RoundedCornerShape
import dev.syncr.core.BrushFamily
import dev.syncr.core.PenLook
import dev.syncr.prototype.notes.InkPreferencesStore
import dev.syncr.prototype.notes.inkColour
import dev.syncr.prototype.ui.Head
import dev.syncr.prototype.ui.PenAction
import dev.syncr.prototype.ui.PenArt
import dev.syncr.prototype.ui.PenArtData
import dev.syncr.prototype.ui.PenHead
import dev.syncr.prototype.ui.SharedTools
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import dev.syncr.prototype.ui.Chip
import dev.syncr.prototype.ui.MenuRow
import dev.syncr.prototype.ui.SyncrIcons
import dev.syncr.prototype.ui.pressGrain
import dev.syncr.prototype.ui.theme.Radius
import dev.syncr.prototype.ui.theme.Space
import dev.syncr.prototype.ui.theme.Syncr
import dev.syncr.prototype.ui.theme.TouchTarget
import dev.syncr.prototype.ui.theme.floatingSurface

/** What the pad's buttons do. Tools are not here: they are chosen on the Mac's tool bar. */
class PadRailActions(
    val toggleTrackpad: () -> Unit,
    val toggleRead: () -> Unit,
    val more: () -> Unit,
    val closeMore: () -> Unit,
    val toggleLocal: () -> Unit,
    val settings: () -> Unit,
    val leave: () -> Unit,
)

/**
 * The pad's three buttons floating at its right edge: Pen or Trackpad, Read, and More (the view, settings and Leave), in the app's
 * hand-drawn glyphs. The tool the pen is on sits apart, in the top right corner ([PadCurrentTool]). Taps are finger input on Compose,
 * never pad input.
 */
@Composable
fun PadRail(state: TabletUiState, actions: PadRailActions, modifier: Modifier = Modifier) {
    // Separate round buttons over the pad's edge (no panel behind them), so the note shows round each one.
    Column(modifier.width(RailWidth), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(Space.s)) {
        RailButton(PenArtData.TRACKPAD, on = state.trackpad,
            label = if (state.trackpad) "Trackpad is on: fingers move the Mac's pointer. Switch to the pen tablet" else "Switch to the finger trackpad",
            onClick = actions.toggleTrackpad)
        RailButton(PenArtData.EYE, on = state.streamRead, enabled = !state.trackpad,
            label = if (state.streamRead) "Read is on: the pad scrolls and zooms the Mac's view, nothing is written. Switch to Edit"
            else "Switch to Read, which scrolls and zooms the Mac's view without writing",
            onClick = actions.toggleRead)
        RailButton(PenArtData.MORE, on = false, label = "More: view, settings and Leave", onClick = actions.more)
    }
}

/**
 * The tool the pen writes with now, large in the pad's top right corner, apart from the buttons: its head, with a short stroke of its
 * ink under a pen or highlighter. Shown only (tools are chosen on the Mac's tool bar): it takes no touch, so the pen writes under it.
 */
@Composable
fun PadCurrentTool(dimmed: Boolean, modifier: Modifier = Modifier) {
    val tools by SharedTools.state.collectAsState()
    val head = when {
        tools.typing -> Head.CARET
        tools.lasso -> Head.LASSO
        tools.eraser -> Head.ERASER
        tools.brush.family == BrushFamily.HIGHLIGHTER -> Head.HIGHLIGHTER
        else -> Head.valueOf((tools.brush.look ?: PenLook.FOUNTAIN).name)
    }
    val inked = !tools.typing && !tools.lasso && !tools.eraser
    val badgeShape = RoundedCornerShape(16.dp)
    Column(modifier
        .shadow(4.dp, badgeShape, clip = false)
        .background(Color(0xE02F2F2D), badgeShape)
        .border(1.dp, Color(0x4DFFFFFF), badgeShape)
        .padding(horizontal = 8.dp, vertical = 6.dp)
        .semantics { contentDescription = "Current tool: ${head.spoken}" }, horizontalAlignment = Alignment.CenterHorizontally) {
        PenHead(head, size = 44.dp, line = if (dimmed) Color(0x73F0EFEA) else Color(0xFFFAF9F5), playKey = head)
        Box(Modifier.padding(top = 3.dp).width(24.dp).height(3.dp)
            .background(if (inked && !dimmed) Color(inkColour(tools.brush, dark = true)) else Color.Transparent, RoundedCornerShape(1.5.dp)))
    }
}

/** The rail's width: one 48 dp button and a little air either side. */
val RailWidth = TouchTarget + 8.dp

@Composable
private fun RailButton(art: PenArt, on: Boolean, label: String, onClick: () -> Unit, enabled: Boolean = true) {
    val c = Syncr.colors
    val press = remember { MutableInteractionSource() }
    val fill = when {
        !enabled -> Color(0xCC242423)
        on -> c.accent
        else -> Color(0xFF3A3A38)
    }
    val rim = when {
        !enabled -> Color(0x29FFFFFF)
        on -> Color(0xFFF3D1D1)
        else -> Color(0x66FFFFFF)
    }
    val glyph = when {
        !enabled -> Color(0x66F0EFEA)
        on -> Color(0xFF181414)
        else -> Color(0xFFFAF9F5)
    }
    Box(Modifier.size(TouchTarget)
        .shadow(if (enabled) 6.dp else 0.dp, Radius.pill, clip = false)
        .background(fill, Radius.pill)
        .border(if (on) 1.5.dp else 1.25.dp, rim, Radius.pill)
        .pressGrain(Radius.pill, enabled = enabled)
        .clickable(press, indication = null, enabled = enabled, role = Role.Button, onClick = onClick)
        .semantics { contentDescription = label; selected = on }, contentAlignment = Alignment.Center) {
        PenAction(art, glyph, size = 24.dp)
    }
}

/** More on the pad: the view (Local or whole), the settings and Leave. A touch outside, or Back, closes it. */
@Composable
fun PadMore(state: TabletUiState, actions: PadRailActions) {
    BackHandler { actions.closeMore() }
    Box(Modifier.fillMaxSize().pointerInput(Unit) {
        awaitEachGesture {
            awaitFirstDown(requireUnconsumed = false).consume()
            waitForUpOrCancellation()?.consume()
            actions.closeMore()
        }
    }, contentAlignment = Alignment.Center) {
        Column(Modifier.width(320.dp).floatingSurface(Radius.card).padding(horizontal = Space.l, vertical = Space.s)
            .pointerInput(Unit) { awaitEachGesture { awaitFirstDown(requireUnconsumed = false).consume(); waitForUpOrCancellation()?.consume() } }) {
            if (!state.trackpad) Choice("View", "Whole view", "Local", second = state.streamLocal,
                if (state.streamLocal) "The pad writes inside a frame on the Mac's page. Switch to the whole view" else "The pad covers the Mac's whole view. Switch to Local", actions.toggleLocal)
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
