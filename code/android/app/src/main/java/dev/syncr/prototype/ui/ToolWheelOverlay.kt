package dev.syncr.prototype.ui

import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.size
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.translate
import androidx.compose.ui.graphics.drawscope.withTransform
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import dev.syncr.prototype.notes.InkPreferences
import dev.syncr.prototype.notes.InkTool
import dev.syncr.prototype.notes.ToolWheel
import dev.syncr.prototype.notes.WheelEvent
import dev.syncr.prototype.notes.WheelTool
import dev.syncr.prototype.ui.theme.Motion
import dev.syncr.prototype.ui.theme.Syncr
import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.roundToInt
import kotlin.math.sin

/** The wheel as the overlay draws it, written from the canvas view's [WheelEvent]s. Read only while laying out and drawing. */
@Stable
class ToolWheelUi {
    var open by mutableStateOf(false)
        private set
    var centre by mutableStateOf(Offset.Zero)
        private set
    var cursor by mutableStateOf(Offset.Zero)
        private set
    /** What letting go chooses. */
    var aim by mutableStateOf<WheelTool?>(null)
        private set

    fun on(event: WheelEvent) {
        when (event) {
            is WheelEvent.Opened -> { centre = Offset(event.cx, event.cy); cursor = Offset(event.x, event.y); open = true }
            is WheelEvent.Moved -> cursor = Offset(event.x, event.y)
            is WheelEvent.Aim -> aim = event.tool
            is WheelEvent.Closed -> open = false
        }
    }
}

/** The tool the wheel shows as current. */
internal val ToolState.wheelTool: WheelTool get() = when {
    typing -> WheelTool.TYPE
    eraser -> WheelTool.ERASER
    lasso -> WheelTool.LASSO
    highlighter -> WheelTool.HIGHLIGHTER
    else -> WheelTool.PEN
}

/** Choosing [tool] on the wheel: as the bar's buttons do (each ink tool with its remembered brush); Type turns on tap-to-type. */
internal fun ToolState.chosen(tool: WheelTool, ink: InkPreferences): ToolState = when (tool) {
    WheelTool.PEN -> copy(eraser = false, lasso = false, typing = false, brush = ink.brushFor(InkTool.of(ink.penLook)))
    WheelTool.HIGHLIGHTER -> copy(eraser = false, lasso = false, typing = false, brush = ink.brushFor(InkTool.HIGHLIGHTER))
    WheelTool.ERASER -> copy(eraser = true, lasso = false, typing = false)
    WheelTool.LASSO -> copy(lasso = true, eraser = false, typing = false)
    WheelTool.TYPE -> copy(typing = true, optionsOpen = false)
}.folded()

private val SPOKES = listOf(WheelTool.HIGHLIGHTER, WheelTool.ERASER, WheelTool.LASSO, WheelTool.TYPE)

/**
 * The S Pen tool wheel (the owner's sketch, 2026-12-01): a disc, translucent towards its edge, with the pen tool in the middle and the
 * highlighter, eraser, lasso and Type on spokes, all drawn as thin loose pen strands. The tool letting go would choose swells (size
 * only, no colour); every tool grows a little as the pen nears it.
 *
 * Built for the pen's speed: it stays composed and is hidden at zero alpha (so the glyphs are never rebuilt on a press), its layer is
 * the wheel's own square, the hand-drawn strands are made once, and the pen's moves and the animations are read only while laying
 * out and drawing, never composing. It takes no input: the canvas view under it reads the pen ([wheel] is its geometry).
 */
@Composable
internal fun ToolWheelOverlay(ui: ToolWheelUi, wheel: ToolWheel, current: WheelTool, penHead: Head) {
    val c = Syncr.colors
    val reduced = Syncr.reducedMotion
    val shown = remember { Animatable(0f) }
    LaunchedEffect(ui.open, reduced) {
        val target = if (ui.open) 1f else 0f
        if (reduced) shown.snapTo(target) else shown.animateTo(target, Motion.wheel(ui.open))
    }
    val lit = WheelTool.entries.map { tool ->
        animateFloatAsState(if (ui.aim == tool && ui.open) 1f else 0f, Motion.wheelAim(reduced), label = "wheel aim")
    }
    val density = LocalDensity.current
    val strand = with(density) { 1.1.dp.toPx() }
    val glyph = 30.dp
    val glyphPx = with(density) { glyph.toPx() }
    // The layer is the disc's own square, centred on the wheel: the edge fade reaches 1.15 of the ring.
    val half = wheel.outerRadius * 1.15f
    val side = with(density) { (half * 2).toDp() }
    val shapes = remember(wheel.outerRadius, wheel.slotRadius, wheel.centreRadius) { WheelShapes(wheel) }
    fun grow(tool: WheelTool) = 1f + 0.1f * wheel.proximity(tool, ui.cursor.x, ui.cursor.y) + 0.16f * lit[tool.ordinal].value
    /** A tool's place in the layer: its offset from the wheel's middle, from the layer's middle. */
    fun local(tool: WheelTool) = Offset(half + wheel.slotX(tool) - wheel.cx, half + wheel.slotY(tool) - wheel.cy)
    Box(Modifier
        .offset { IntOffset((ui.centre.x - half).roundToInt(), (ui.centre.y - half).roundToInt()) }
        .size(side)
        .graphicsLayer {
            val k = shown.value
            alpha = k
            val s = 0.9f + 0.1f * k
            scaleX = s; scaleY = s
        }
        .semantics { contentDescription = "Tool wheel" }) {
        Canvas(Modifier.fillMaxSize()) {
            if (shown.value == 0f) return@Canvas
            val mid = Offset(half, half)
            // The disc: near solid behind the tools, translucent across its outer band (the page shows through), gone just past the ring.
            drawCircle(Brush.radialGradient(0f to c.surface1.copy(alpha = 0.94f), 0.45f to c.surface1.copy(alpha = 0.9f),
                0.7f to c.surface1.copy(alpha = 0.5f), 0.87f to c.surface1.copy(alpha = 0.32f), 1f to Color.Transparent,
                center = mid, radius = half), half, mid)
            val pen = c.ink.copy(alpha = 0.7f)
            val faint = pen.copy(alpha = pen.alpha * 0.45f)
            translate(mid.x, mid.y) {
                drawPath(shapes.ring, pen, style = Stroke(strand, cap = StrokeCap.Round))
                drawPath(shapes.ringEcho, faint, style = Stroke(strand * 0.8f, cap = StrokeCap.Round))
            }
            for (tool in SPOKES) {
                val slot = local(tool)
                val dir = (slot - mid) / wheel.arm
                val from = mid + dir * (wheel.centreRadius * grow(WheelTool.PEN) + strand * 5)
                val to = slot - dir * (wheel.slotRadius * grow(tool) + strand * 5)
                val bow = (tool.ordinal - 2) * strand * 2.2f
                val m = (from + to) / 2f + Offset(-dir.y, dir.x) * bow
                drawPath(shapes.spokes[tool.ordinal].apply { reset(); moveTo(from.x, from.y); quadraticTo(m.x, m.y, to.x, to.y) }, pen,
                    style = Stroke(strand, cap = StrokeCap.Round))
            }
            for (tool in WheelTool.entries) {
                val slot = local(tool)
                val g = grow(tool)
                drawCircle(if (tool == current) c.surface3 else c.surface2, wheel.radius(tool) * g, slot)
                withTransform({ translate(slot.x, slot.y); scale(g, g, Offset.Zero) }) {
                    drawPath(shapes.slots[tool.ordinal], pen, style = Stroke(strand / g, cap = StrokeCap.Round))
                    drawPath(shapes.echoes[tool.ordinal], faint, style = Stroke(strand * 0.8f / g, cap = StrokeCap.Round))
                }
            }
        }
        for (tool in WheelTool.entries) {
            val head = when (tool) {
                WheelTool.PEN -> penHead
                WheelTool.HIGHLIGHTER -> Head.HIGHLIGHTER
                WheelTool.ERASER -> Head.ERASER
                WheelTool.LASSO -> Head.LASSO
                WheelTool.TYPE -> Head.CARET
            }
            Box(Modifier
                .offset { val p = local(tool); IntOffset((p.x - glyphPx / 2).roundToInt(), (p.y - glyphPx / 2).roundToInt()) }
                .size(glyph)
                .graphicsLayer { val k = grow(tool); scaleX = k; scaleY = k }
                .semantics { contentDescription = head.spoken }) {
                PenHead(head, size = glyph, line = c.ink)
            }
        }
    }
}

/** The wheel's hand-drawn strands, made once for its radii, each centred on (0, 0): two per circle, the second fainter and a hair wider. */
private class WheelShapes(wheel: ToolWheel) {
    val ring = sketchCircle(wheel.outerRadius, 11)
    val ringEcho = sketchCircle(wheel.outerRadius * 1.018f, 18)
    val slots = WheelTool.entries.map { sketchCircle(wheel.radius(it), 3 + it.ordinal * 5) }
    val echoes = WheelTool.entries.map { sketchCircle(wheel.radius(it) * 1.018f, 10 + it.ordinal * 5) }
    /** One per tool, remade each time it is drawn (its ends follow the tools' sizes). */
    val spokes = WheelTool.entries.map { Path() }
}

/** A hand-drawn circle: it wanders a little off round and drifts in as it goes, so its ends pass each other instead of closing. */
private fun sketchCircle(r: Float, seed: Int): Path {
    val path = Path()
    val phase = seed * 1.618f
    val start = (seed * 2.399f) % (2 * PI).toFloat()
    val sweep = (2 * PI).toFloat() + 0.32f
    val n = 64
    for (i in 0..n) {
        val t = i / n.toFloat()
        val a = start + sweep * t
        val k = 1f + 0.02f * sin(2 * a + phase) + 0.012f * sin(3 * a + phase * 1.7f) - 0.028f * t
        val x = r * k * cos(a); val y = r * k * sin(a)
        if (i == 0) path.moveTo(x, y) else path.lineTo(x, y)
    }
    return path
}
