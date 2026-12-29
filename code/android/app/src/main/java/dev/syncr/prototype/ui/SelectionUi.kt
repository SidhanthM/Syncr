package dev.syncr.prototype.ui

import android.graphics.RectF
import androidx.compose.animation.core.Animatable
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.height
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.pointer.pointerInput
import dev.syncr.prototype.notes.Thickness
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
import androidx.compose.foundation.layout.widthIn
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
private class PillAction(val art: PenArt, val label: String, val on: Boolean = false, val tint: Color? = null, val onClick: () -> Unit)

/** A pill's surface: arrives and leaves behind a soft front, is not composed once gone, and stands still at rest. */
@Composable
private fun FrontSurface(visible: Boolean, modifier: Modifier, content: @Composable () -> Unit) {
    val reduced = Syncr.reducedMotion
    val p = remember { Animatable(if (visible) 1f else 0f) }
    LaunchedEffect(visible, reduced) {
        val target = if (visible) 1f else 0f
        if (reduced) p.snapTo(target) else p.animateTo(target, Motion.softFront())
    }
    if (visible || p.value > 0f) Box(modifier.dissolve(Front.Writing) { p.value }) { content() }
}

/**
 * Everything the selection puts on top of the canvas: the pill of actions above the box (hidden while a gesture
 * moves it), the Style panel, and the Paste pill offered after a tap on empty paper. Screen pixels, in the canvas's own frame.
 */
@Composable
internal fun SelectionOverlay(view: NoteCanvasView?, box: RectF?, dragging: Boolean, ink: Brush?, styleOpen: Boolean, onStyleOpen: (Boolean) -> Unit,
    paste: Pair<Float, Float>?, onPasted: () -> Unit, dark: Boolean, onAsk: (() -> Unit)? = null, onDraw: (() -> Unit)? = null) {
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
            val widest = with(density) { (screen.width - 2 * inset).coerceAtLeast(0f).toDp() }
            FrontSurface(visible, Modifier.offset { IntOffset(pillAt.first.toInt(), pillAt.second.toInt()) }.widthIn(max = widest).onSizeChanged { pill = it }) {
                SelectionPill(
                    listOfNotNull(
                        onAsk?.let { PillAction(PenArtData.AILASSO, "Ask", onClick = it) },
                        onDraw?.let { PillAction(PenArtData.FOUNTAIN, "Draw", onClick = it) },
                        PillAction(PenArtData.STYLE, "Style", styleOpen, tint = ink?.let { brush -> Syncr.colors.onChrome { inkColour(brush, it) } } ?: Syncr.colors.accent) { onStyleOpen(!styleOpen) },
                        PillAction(PenArtData.COPY, "Copy") { view?.copySelection() },
                        PillAction(PenArtData.CUT, "Cut") { onStyleOpen(false); view?.cutSelection() },
                        PillAction(PenArtData.DUPLICATE, "Duplicate") { onStyleOpen(false); view?.duplicateSelection() },
                        PillAction(PenArtData.BIN, "Delete", tint = Syncr.colors.destructive) { onStyleOpen(false); view?.deleteSelection() },
                    ))
            }
            if (styleOpen && visible) {
                // Clear of both the pill and the box, so the strokes stay in view while the panel's slider previews them.
                val pillBox = Bounds(minOf(pillAt.first, rect.left), minOf(pillAt.second, rect.top),
                    maxOf(pillAt.first + pill.width, rect.right), maxOf(pillAt.second + pill.height, rect.bottom))
                val at = PillPlacement.place(pillBox, panel.width.toFloat(), panel.height.toFloat(), frame, gap, inset)
                Box(Modifier.offset { IntOffset(at.first.toInt(), at.second.toInt()) }.onSizeChanged { panel = it }) {
                    StylePanel(onChange = { view?.styleSelection(it) }, onPreview = { view?.previewThickness(it) })
                }
            }
        }
        if (paste != null) {
            var size by remember { mutableStateOf(IntSize.Zero) }
            val at = PillPlacement.pasteAt(paste, size.width.toFloat(), size.height.toFloat(), frame, inset)
            FrontSurface(true, Modifier.offset { IntOffset(at.first.toInt(), at.second.toInt()) }.onSizeChanged { size = it }) {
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
            Box(Modifier.weight(1f, fill = false).heightIn(min = TouchTarget).width(if (label == null) TouchTarget else 96.dp).clickable(role = Role.Button, onClickLabel = action.label, onClick = action.onClick)
                .semantics { contentDescription = action.label }, contentAlignment = Alignment.Center) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Space.xs)) {
                    PenAction(action.art, action.tint ?: if (action.on) c.accent else c.ink, size = 26.dp)
                    if (label != null) Text(label, style = Syncr.type.label, color = c.ink, maxLines = 1)
                }
            }
        }
    }
}

/** Style panel: colour, thickness step, pen. Each changes only that attribute; text takes colour only. */
@Composable
private fun StylePanel(onChange: (StyleChange) -> Unit, onPreview: (Float?) -> Unit) {
    val c = Syncr.colors
    val context = LocalContext.current
    val ink by remember(context) { InkPreferencesStore.state(context) }.collectAsState()
    var picker by remember { mutableStateOf(false) }
    if (picker) {
        InkPicker(ink.pickerStart(InkTool.FOUNTAIN), ink.recentInks, null,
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
                    ColourDot(c.onChrome { inkColour(Brush(BrushFamily.PEN, BrushSize.MEDIUM, colour), it) }, selected = false)
                }
            }
        }
        Row(Modifier.fillMaxWidth().clickable(role = Role.Button) { picker = true }.heightIn(min = 40.dp).padding(horizontal = Space.s)
            .semantics { contentDescription = "More colours" }, verticalAlignment = Alignment.CenterVertically) {
            Text("More colours", style = Syncr.type.label, color = c.muted, modifier = Modifier.weight(1f))
        }
        ThicknessSlider(onPreview = onPreview, onCommit = { onPreview(null); onChange(StyleChange.Scale(it)) })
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

/**
 * The thickness slider: a thin mark at the left end, a thick one at the right, the thumb at 1x in the middle. Dragging scales the
 * selected strokes live ([onPreview], 0.25x to 4x by ratio); releasing commits once ([onCommit]), which is one undo step.
 */
@Composable
private fun ThicknessSlider(onPreview: (Float?) -> Unit, onCommit: (Float) -> Unit) {
    val c = Syncr.colors
    var t by remember { mutableStateOf(0.5f) }
    var width by remember { mutableStateOf(1f) }
    val latestPreview by androidx.compose.runtime.rememberUpdatedState(onPreview)
    val latestCommit by androidx.compose.runtime.rememberUpdatedState(onCommit)
    Box(Modifier.fillMaxWidth().height(TouchTarget).onSizeChanged { width = it.width.toFloat() }
        .pointerInput(Unit) {
            fun at(x: Float) = ((x - 12.dp.toPx()) / (size.width - 24.dp.toPx())).coerceIn(0f, 1f)
            awaitEachGesture {
                val down = awaitFirstDown()
                down.consume()
                t = at(down.position.x); latestPreview(Thickness.factor(t))
                while (true) {
                    val event = awaitPointerEvent()
                    val change = event.changes.firstOrNull() ?: break
                    if (!change.pressed) { change.consume(); break }
                    t = at(change.position.x); latestPreview(Thickness.factor(t)); change.consume()
                }
                latestCommit(Thickness.factor(t)); t = 0.5f
            }
        }
        .semantics { contentDescription = "Stroke thickness, ${"%.2f".format(Thickness.factor(t))} times" }) {
        Canvas(Modifier.fillMaxSize()) {
            val pad = 12.dp.toPx(); val y = size.height / 2
            drawLine(c.lineStrong, Offset(pad, y), Offset(size.width - pad, y), strokeWidth = 2.dp.toPx(), cap = StrokeCap.Round)
            // The two ends: a thin mark and a thick one.
            drawLine(c.muted, Offset(pad, y - 7.dp.toPx()), Offset(pad, y + 7.dp.toPx()), strokeWidth = 1.dp.toPx(), cap = StrokeCap.Round)
            drawLine(c.muted, Offset(size.width - pad, y - 7.dp.toPx()), Offset(size.width - pad, y + 7.dp.toPx()), strokeWidth = 5.dp.toPx(), cap = StrokeCap.Round)
            val x = pad + (size.width - 2 * pad) * t
            drawCircle(c.surface2, 10.dp.toPx(), Offset(x, y)); drawCircle(c.accent, 10.dp.toPx(), Offset(x, y), style = Stroke(2.dp.toPx()))
        }
    }
}

/** The Lasso tool's options: Freeform or Box, remembered. */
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
