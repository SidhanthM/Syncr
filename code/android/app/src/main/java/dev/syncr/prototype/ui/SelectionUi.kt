package dev.syncr.prototype.ui

import android.graphics.RectF
import androidx.compose.animation.core.Animatable
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.paneTitle
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import dev.syncr.core.Brush
import dev.syncr.core.BrushFamily
import dev.syncr.core.BrushSize
import dev.syncr.core.InkColour
import dev.syncr.core.Oklch
import dev.syncr.prototype.notes.Bounds
import dev.syncr.prototype.notes.Ink
import dev.syncr.prototype.notes.InkPreferencesStore
import dev.syncr.prototype.notes.InkTool
import dev.syncr.prototype.notes.NoteCanvasView
import dev.syncr.prototype.notes.PillPlacement
import dev.syncr.prototype.notes.StyleChange
import dev.syncr.prototype.notes.inkColour
import dev.syncr.prototype.stipple.Front
import dev.syncr.prototype.ui.theme.Motion
import dev.syncr.prototype.ui.theme.Radius
import dev.syncr.prototype.ui.theme.Space
import dev.syncr.prototype.ui.theme.Syncr
import dev.syncr.prototype.ui.theme.TouchTarget
import dev.syncr.prototype.ui.theme.floatingSurface

/** One action of the pill: a feathered glyph and what it is called. */
private class PillAction(val art: PenArt, val label: String, val on: Boolean = false, val onClick: () -> Unit)

/** A pill's surface: arrives and leaves as grain (flow-v1 A.1), is not composed once gone, and stands still at rest. */
@Composable
private fun GrainSurface(visible: Boolean, modifier: Modifier, content: @Composable () -> Unit) {
    val reduced = Syncr.reducedMotion
    val p = remember { Animatable(if (visible) 1f else 0f) }
    LaunchedEffect(visible, reduced) {
        val target = if (visible) 1f else 0f
        if (reduced) p.snapTo(target) else p.animateTo(target, Motion.grain())
    }
    if (visible || p.value > 0f) Box(modifier.dissolve(Front.Writing) { p.value }) { content() }
}

/**
 * Everything the selection puts on top of the canvas (flow-v1 S.3): the pill of actions above the box (hidden while a gesture
 * moves it), the Style panel, and the Paste pill offered after a tap on empty paper. Screen pixels, in the canvas's own frame.
 */
@Composable
internal fun SelectionOverlay(view: NoteCanvasView?, box: RectF?, dragging: Boolean, styleOpen: Boolean, onStyleOpen: (Boolean) -> Unit,
    paste: Pair<Float, Float>?, onPasted: () -> Unit, dark: Boolean) {
    val density = LocalDensity.current
    var screen by remember { mutableStateOf(IntSize.Zero) }
    val gap = with(density) { 8.dp.toPx() }
    // Above the box the pill clears the turn handle, which stands 28 dp over the top edge.
    val gapAbove = with(density) { (28 + 5 + 8).dp.toPx() }
    val inset = with(density) { 8.dp.toPx() }
    Box(Modifier.fillMaxSize().onSizeChanged { screen = it }) {
        val visible = box != null && !dragging
        var pill by remember { mutableStateOf(IntSize.Zero) }
        var panel by remember { mutableStateOf(IntSize.Zero) }
        val frame = Bounds(0f, 0f, screen.width.toFloat(), screen.height.toFloat())
        val rect = box?.let { Bounds(it.left, it.top, it.right, it.bottom) }
        val pillAt = rect?.let { PillPlacement.place(it, pill.width.toFloat(), pill.height.toFloat(), frame, gap, inset, gapAbove) }
        if (rect != null && pillAt != null) {
            GrainSurface(visible, Modifier.offset { IntOffset(pillAt.first.toInt(), pillAt.second.toInt()) }.onSizeChanged { pill = it }) {
                SelectionPill(
                    listOf(
                        PillAction(PenArtData.STYLE, "Style", styleOpen) { onStyleOpen(!styleOpen) },
                        PillAction(PenArtData.COPY, "Copy") { view?.copySelection() },
                        PillAction(PenArtData.CUT, "Cut") { onStyleOpen(false); view?.cutSelection() },
                        PillAction(PenArtData.DUPLICATE, "Duplicate") { onStyleOpen(false); view?.duplicateSelection() },
                        PillAction(PenArtData.BIN, "Delete") { onStyleOpen(false); view?.deleteSelection() },
                    ))
            }
            if (styleOpen && visible) {
                val pillBox = Bounds(pillAt.first, pillAt.second, pillAt.first + pill.width, pillAt.second + pill.height)
                val at = PillPlacement.place(pillBox, panel.width.toFloat(), panel.height.toFloat(), frame, gap, inset)
                Box(Modifier.offset { IntOffset(at.first.toInt(), at.second.toInt()) }.onSizeChanged { panel = it }) {
                    StylePanel(dark, onChange = { view?.styleSelection(it) })
                }
            }
        }
        if (paste != null) {
            var size by remember { mutableStateOf(IntSize.Zero) }
            val at = PillPlacement.pasteAt(paste, size.width.toFloat(), size.height.toFloat(), frame, inset)
            GrainSurface(true, Modifier.offset { IntOffset(at.first.toInt(), at.second.toInt()) }.onSizeChanged { size = it }) {
                SelectionPill(listOf(PillAction(PenArtData.PASTE, "Paste") { view?.pasteAt(paste.first, paste.second); onPasted() }), label = "Paste")
            }
        }
    }
}

/** The pill: own-widget glyph buttons on the floating surface. */
@Composable
private fun SelectionPill(actions: List<PillAction>, label: String? = null) {
    val c = Syncr.colors
    Row(Modifier.floatingSurface().padding(horizontal = Space.xs).semantics { paneTitle = "Selection actions" },
        verticalAlignment = Alignment.CenterVertically) {
        actions.forEach { action ->
            Box(Modifier.heightIn(min = TouchTarget).width(if (label == null) TouchTarget else 96.dp).clickable(role = Role.Button, onClickLabel = action.label, onClick = action.onClick)
                .semantics { contentDescription = action.label }, contentAlignment = Alignment.Center) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Space.xs)) {
                    PenAction(action.art, if (action.on) c.accent else c.ink, size = 26.dp)
                    if (label != null) Text(label, style = Syncr.type.label, color = c.ink, maxLines = 1)
                }
            }
        }
    }
}

/**
 * The Style panel: colour (the five inks first, then the whole picker), thickness (a step thinner or thicker), pen (fountain,
 * ballpoint, fineliner, highlighter). Each tap changes only that attribute of each stroke, and text takes colour only.
 */
@Composable
private fun StylePanel(dark: Boolean, onChange: (StyleChange) -> Unit) {
    val c = Syncr.colors
    val context = LocalContext.current
    val ink by remember(context) { InkPreferencesStore.state(context) }.collectAsState()
    var picker by remember { mutableStateOf(false) }
    if (picker) {
        InkPicker(ink.pickerStart(InkTool.FOUNTAIN), ink.recentInks, null, onChange = {},
            onCommit = { oklch -> InkPreferencesStore.update(context) { it.withInk(InkTool.FOUNTAIN, Ink.Custom(oklch)) }; onChange(StyleChange.Ink(Ink.Custom(oklch))) },
            onNamed = { onChange(StyleChange.Ink(Ink.Named(it))) }, onClose = { picker = false })
        return
    }
    Column(Modifier.width(280.dp).floatingSurface(Radius.card).padding(Space.s).semantics { paneTitle = "Style" },
        verticalArrangement = Arrangement.spacedBy(Space.s)) {
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceEvenly, verticalAlignment = Alignment.CenterVertically) {
            InkColour.entries.forEach { colour ->
                Box(Modifier.size(TouchTarget).clickable(role = Role.Button) { onChange(StyleChange.Ink(Ink.Named(colour))) }
                    .semantics { contentDescription = "Colour ${colour.inkName()}" }, contentAlignment = Alignment.Center) {
                    ColourDot(Color(inkColour(Brush(BrushFamily.PEN, BrushSize.MEDIUM, colour), dark)), selected = false)
                }
            }
        }
        Row(Modifier.fillMaxWidth().clickable(role = Role.Button) { picker = true }.heightIn(min = 40.dp).padding(horizontal = Space.s)
            .semantics { contentDescription = "More colours" }, verticalAlignment = Alignment.CenterVertically) {
            Text("More colours", style = Syncr.type.label, color = c.muted, modifier = Modifier.weight(1f))
        }
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(Space.xs)) {
            StyleChip("Thinner", Modifier.weight(1f)) { onChange(StyleChange.Thinner) }
            StyleChip("Thicker", Modifier.weight(1f)) { onChange(StyleChange.Thicker) }
        }
        Row(Modifier.fillMaxWidth().selectableGroup(), horizontalArrangement = Arrangement.SpaceEvenly, verticalAlignment = Alignment.CenterVertically) {
            for (tool in InkTool.entries) {
                val head = when (tool) {
                    InkTool.FOUNTAIN -> Head.FOUNTAIN; InkTool.BALLPOINT -> Head.BALLPOINT
                    InkTool.FINELINER -> Head.FINELINER; InkTool.HIGHLIGHTER -> Head.HIGHLIGHTER
                }
                Box(Modifier.size(TouchTarget + 4.dp).clickable(role = Role.Button) { onChange(StyleChange.Pen(tool)) }
                    .semantics { contentDescription = "Make selection ${head.spoken.lowercase()}" }, contentAlignment = Alignment.Center) {
                    PenHead(head, size = 40.dp)
                }
            }
        }
    }
}

@Composable
private fun StyleChip(label: String, modifier: Modifier, onClick: () -> Unit) {
    val c = Syncr.colors
    Box(modifier.heightIn(min = 40.dp).background(c.selectedFill, Radius.pill).clickable(role = Role.Button, onClick = onClick)
        .semantics { contentDescription = "Make strokes ${label.lowercase()}" }, contentAlignment = Alignment.Center) {
        Text(label, style = Syncr.type.label, color = c.ink, maxLines = 1)
    }
}

/** The Lasso tool's options (flow-v1 S.1): Freeform or Box, remembered. */
@Composable
internal fun LassoOptions(box: Boolean, onBox: (Boolean) -> Unit) {
    val c = Syncr.colors
    Row(Modifier.floatingSurface(Radius.card).padding(Space.s).selectableGroup(), horizontalArrangement = Arrangement.spacedBy(Space.xs),
        verticalAlignment = Alignment.CenterVertically) {
        listOf(false to "Freeform", true to "Box").forEach { (isBox, name) ->
            val selected = box == isBox
            Row(Modifier.heightIn(min = TouchTarget).background(if (selected) c.selectedFill else Color.Transparent, Radius.pill)
                .selectable(selected, role = Role.RadioButton) { onBox(isBox) }.padding(horizontal = Space.m)
                .semantics { contentDescription = "$name lasso" }, verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(Space.xs)) {
                PenAction(if (isBox) PenArtData.BOXLASSO else PenArtData.LASSO, c.ink, size = 24.dp)
                Text(name, style = Syncr.type.label, color = c.ink, maxLines = 1)
            }
        }
    }
}
