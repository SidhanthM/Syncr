package dev.syncr.prototype.ui

import androidx.compose.animation.core.Animatable
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.layout
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.unit.dp
import dev.syncr.prototype.ui.theme.Motion
import dev.syncr.prototype.ui.theme.Radius
import dev.syncr.prototype.ui.theme.Space
import dev.syncr.prototype.ui.theme.Syncr
import dev.syncr.prototype.ui.theme.floatingSurface
import kotlin.math.roundToInt

/** The New bubble's resting disc, a little larger than the editor's so the thumb finds it. */
internal val NewDisc = 52.dp
private val ItemWidth = 72.dp

/**
 * New (flow-v1 H.6): a bubble at the bottom right, built like the editor's tool bubble (a raised disc with a strong edge that
 * stretches into a pill on the shape curve). Tap: it opens into Note, Canvas and More, the disc's own place showing Close.
 * Note and Canvas make one at once and open it; More holds the page-setup screen and Import. The nib's lines leave as
 * grain as it opens and Close is written in; nothing moves at rest.
 */
@Composable
internal fun NewBubble(open: Boolean, onOpen: (Boolean) -> Unit, enabled: Boolean, onNote: (Offset) -> Unit, onCanvas: (Offset) -> Unit,
    more: @Composable (dismiss: () -> Unit) -> Unit, modifier: Modifier = Modifier, onCentre: (Offset) -> Unit = {}) {
    val c = Syncr.colors
    val reduced = Syncr.reducedMotion
    val progress = remember { Animatable(if (open) 1f else 0f) }
    LaunchedEffect(open, reduced) { if (reduced) progress.snapTo(if (open) 1f else 0f) else progress.animateTo(if (open) 1f else 0f, Motion.shape()) }
    var moreOpen by remember { mutableStateOf(false) }
    var centre by remember { mutableStateOf(Offset.Zero) }
    val showing = open || progress.value > 0.001f
    val items = 3
    Box(modifier.height(NewDisc)
        .layout { measurable, constraints ->
            // The pill grows from the disc towards the left, anchored at the right edge.
            val full = (NewDisc + ItemWidth * items).roundToPx()
            val disc = NewDisc.roundToPx()
            val w = (disc + (full - disc) * progress.value).roundToInt()
            val p = measurable.measure(constraints.copy(minWidth = w, maxWidth = w, minHeight = disc, maxHeight = disc))
            layout(w, disc) { p.place(0, 0) }
        }
        .floatingSurface(Radius.pill).border(2.dp, c.accent, Radius.pill)
        .onGloballyPositioned { c0 -> centre = c0.localToWindow(Offset(c0.size.width - c0.size.height / 2f, c0.size.height / 2f)); onCentre(centre) }) {
        if (showing) Row(Modifier.align(Alignment.CenterEnd).fillMaxHeight()) {
            BubbleItem(0, progress, "New note", "Note", PenArtData.NOTE, enabled) { onOpen(false); onNote(centre) }
            BubbleItem(1, progress, "New canvas", "Canvas", PenArtData.CANVAS, enabled) { onOpen(false); onCanvas(centre) }
            Box {
                BubbleItem(2, progress, "More: note with page setup, import a file", "More", PenArtData.MORE, enabled) { moreOpen = true }
                if (moreOpen) more { moreOpen = false; onOpen(false) }
            }
            Box(Modifier.size(NewDisc).pressGrain(Radius.pill)
                .clickable(remember { MutableInteractionSource() }, indication = null, role = Role.Button) { onOpen(false) }
                .semantics { contentDescription = "Close"; stateDescription = "New menu is open" }, contentAlignment = Alignment.Center) {
                InkGlyph(PenArtData.CLOSE, c.ink, size = 28.dp, playKey = open, playOnFirst = open)
            }
        }
        // The resting disc: the nib with a plus. Its lines leave as grain as the pill opens.
        if (!open || progress.value < 0.5f) Box(Modifier.align(Alignment.CenterEnd).size(NewDisc).pressGrain(Radius.pill, enabled = enabled)
            .clickable(remember { MutableInteractionSource() }, indication = null, enabled = enabled && !open, role = Role.Button) { onOpen(true) }
            .semantics { contentDescription = "New, note or canvas"; stateDescription = "Opens a short menu" }, contentAlignment = Alignment.Center) {
            Box(Modifier.size(38.dp).dissolve { 1f - (progress.value / 0.4f).coerceIn(0f, 1f) }) {
                PenAction(PenArtData.NIBPLUS, if (enabled) c.ink else c.faint, size = 38.dp)
            }
        }
    }
}

@Composable
private fun BubbleItem(index: Int, progress: Animatable<Float, androidx.compose.animation.core.AnimationVector1D>, description: String, label: String,
    art: PenArt, enabled: Boolean, onClick: () -> Unit) {
    val c = Syncr.colors
    Column(Modifier.width(ItemWidth).fillMaxHeight()
        .graphicsLayer { alpha = ((progress.value - 0.25f - index * 0.12f) / 0.4f).coerceIn(0f, 1f) }
        .pressGrain(Radius.pill, enabled = enabled)
        .clickable(remember { MutableInteractionSource() }, indication = null, enabled = enabled, role = Role.Button, onClick = onClick)
        .semantics { contentDescription = description },
        horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = androidx.compose.foundation.layout.Arrangement.Center) {
        PenAction(art, if (enabled) c.ink else c.faint, size = 26.dp)
        Text(label, style = Syncr.type.caption, color = if (enabled) c.muted else c.faint, maxLines = 1)
    }
}
