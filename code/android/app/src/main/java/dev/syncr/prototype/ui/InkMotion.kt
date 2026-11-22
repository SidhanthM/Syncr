package dev.syncr.prototype.ui

import androidx.compose.animation.core.Animatable
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.size
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.composed
import androidx.compose.ui.draw.drawWithCache
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ColorFilter
import androidx.compose.ui.graphics.FilterQuality
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.RectangleShape
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.clipPath
import androidx.compose.ui.graphics.drawscope.scale
import androidx.compose.ui.graphics.Outline
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChanged
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import dev.syncr.prototype.stipple.Front
import dev.syncr.prototype.stipple.Stipple
import dev.syncr.prototype.stipple.Strands
import dev.syncr.prototype.ui.theme.Motion
import dev.syncr.prototype.ui.theme.Syncr
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/*
 * "Ink and grain" (flow-v1 A): lines are written, surfaces are grain.
 *  - A line (glyph, outline, rule) appears by being written strand by strand, longest first, and leaves as grain.
 *  - A surface (card, sheet, menu, thumbnail, a pressed state) appears and leaves as the Bayer dissolve from a Front.
 *  - Written in: outline and fill together; the line leads, the grain starts at 35 % of the time.
 * Nothing here loops, bounces or plays twice for one cause; with reduced motion everything is simply there.
 */

/** The grain's share of a written-in item's progress: starts at [Motion.WRITTEN_GRAIN_START], ends with it. */
internal fun grainShare(p: Float): Float = ((p - Motion.WRITTEN_GRAIN_START) / (1f - Motion.WRITTEN_GRAIN_START)).coerceIn(0f, 1f)

/** Strands drawn from a list, cached: the whole line is one path at rest, and a line being written draws one strand at a time. */
internal class InkLine(strands: List<PenStrand>) {
    private val shapes = PenShapes(strands)
    private val lengths = FloatArray(strands.size) { strands[it].length.coerceAtLeast(0.001f) }
    private val total = lengths.sum().coerceAtLeast(0.001f)
    private val rest: Path by lazy(LazyThreadSafetyMode.NONE) {
        Path().also { p ->
            for (o in shapes.outlines) {
                var first = true
                o.forEachPolygonPoint(1f) { x, y -> if (first) { p.moveTo(x, y); first = false } else p.lineTo(x, y) }
                p.close()
            }
        }
    }

    /** Where the first strand starts, as fractions of [width] by [height] (the origin of a written-in grain). */
    val startX = strands.firstOrNull()?.xyh?.getOrNull(0) ?: 0f
    val startY = strands.firstOrNull()?.xyh?.getOrNull(1) ?: 0f

    fun draw(scope: DrawScope, progress: Float, color: Color) {
        if (progress <= 0f) return
        if (progress >= 1f) { scope.drawPath(rest, color); return }
        var start = 0f
        val reached = progress * total
        for (i in lengths.indices) {
            val f = ((reached - start) / lengths[i]).coerceIn(0f, 1f)
            start += lengths[i]
            if (f <= 0f) break
            scope.drawPath(shapes.of(i, f), color)
        }
    }
}

private fun Float.orDebug(): Float = StippleDebug.freeze ?: this

/** Look for strands drawn at [density]: the glyph recipe is tuned for a 24-unit sheet shown about 34 dp tall, so one unit is about 1.4 dp. */
private fun look(density: Float, weight: Float = 1.4f) = Strands.Look(unit = 1.4f * density, weight = weight)

/** An outline of feathered strands around the item, written on as [progress] (0..1) runs; one path at rest. Drawn over the content, past the corners a little. */
@Composable
internal fun Modifier.writtenOutline(seed: Long, radius: Dp, color: Color, progress: () -> Float = { 1f }, weight: Float = 1.4f): Modifier {
    val density = LocalDensity.current.density
    return drawWithCache {
        val line = InkLine(Strands.roundedRect(0f, 0f, size.width, size.height, radius.toPx(), seed, look(density, weight)))
        onDrawWithContent { drawContent(); line.draw(this, progress().orDebug(), color) }
    }
}

/** A written rule across the bottom of the item (a label's underline, a divider), written on as [progress] runs. */
@Composable
internal fun Modifier.writtenRule(seed: Long, color: Color, progress: () -> Float = { 1f }, fromLeft: Float = 0f, toRight: Float = 1f, weight: Float = 1.4f): Modifier {
    val density = LocalDensity.current.density
    return drawWithCache {
        val y = size.height - 1.dp.toPx()
        val line = InkLine(Strands.rule(size.width * fromLeft, y, size.width * toRight, seed, look(density, weight)))
        onDrawWithContent { drawContent(); line.draw(this, progress().orDebug(), color) }
    }
}

/**
 * Written in: the outline is written strand by strand from 0, and the surface inside comes in as grain from 35 % of the time,
 * starting where the first strand began. Apply before the item's own background so the background is part of the grain.
 */
@Composable
internal fun Modifier.writtenIn(progress: () -> Float, seed: Long, radius: Dp, outline: Color?, weight: Float = 1.4f): Modifier {
    val density = LocalDensity.current.density
    var size by remember { mutableStateOf(IntSize.Zero) }
    val line = remember(seed, size, density, radius, weight) {
        if (outline == null || size.width < 1) null
        else InkLine(Strands.roundedRect(0f, 0f, size.width.toFloat(), size.height.toFloat(), radius.value * density, seed, look(density, weight)))
    }
    val front = remember(line, size) { line?.let { Front.From(it.startX / size.width, it.startY / size.height) } ?: Front.From(0f, 0f) }
    return this.onSizeChanged { size = it }
        .drawWithContent { drawContent(); if (outline != null) line?.draw(this, progress().orDebug(), outline) }
        .dissolve(front) { grainShare(progress()) }
}

/** A thumbnail or other surface arriving later than its card: it comes in as grain once, from the writing direction, when [ready] turns true. No layer once it is in. */
@Composable
internal fun Modifier.grainsInWhenReady(ready: Boolean, front: Front = Front.Writing): Modifier {
    val reduced = Syncr.reducedMotion
    val p = remember { Animatable(if (ready) 1f else 0f) }
    val running by remember(p) { androidx.compose.runtime.derivedStateOf { p.value < 1f } }
    LaunchedEffect(ready) { if (ready && p.value < 1f) { if (reduced) p.snapTo(1f) else p.animateTo(1f, Motion.grain()) } }
    return if (running) dissolve(front) { p.value } else this
}

/**
 * The grain under a finger (flow-v1 A.4): a patch spreading from the touch point to the item's bounds over [Motion.PRESS_MS],
 * reaching [Motion.PRESS_DENSITY] of the cells, gone [Motion.PRESS_MS] after release. It never takes the touch, and a touch
 * that turns into a scroll cancels it. Apply above the item's click handling.
 */
@Composable
internal fun Modifier.pressGrain(shape: Shape = RectangleShape, ink: Color = Syncr.colors.ink, enabled: Boolean = true): Modifier = composed {
    val reduced = Syncr.reducedMotion
    val cellPx = with(LocalDensity.current) { Motion.STIPPLE_CELL_DP.dp.toPx() }
    val progress = remember { Animatable(0f) }
    var size by remember { mutableStateOf(IntSize.Zero) }
    var front by remember { mutableStateOf<Front>(Front.From(0.5f, 0.5f)) }
    val key = if (size.width < 1 || size.height < 1) null else GrainMasks.key(size, cellPx, front, Motion.PRESS_DENSITY)
    var masks by remember(key) { mutableStateOf(key?.let(GrainMasks::peek)) }
    LaunchedEffect(key) { if (key != null && masks == null) masks = withContext(Dispatchers.Default) { GrainMasks.build(key, front) } }
    val tint = remember(ink) { ColorFilter.tint(ink.copy(alpha = 0.55f), BlendMode.SrcIn) }
    val clipHolder = remember(size) { arrayOfNulls<Path>(1) }
    this.onSizeChanged { size = it }
        .pointerInput(enabled) {
            if (!enabled) return@pointerInput
            kotlinx.coroutines.coroutineScope {
                while (true) {
                    val down = awaitPointerEventScope { awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial) }
                    front = Front.From(down.position.x / this@pointerInput.size.width.coerceAtLeast(1), down.position.y / this@pointerInput.size.height.coerceAtLeast(1))
                    val spreading = launch {
                        delay(Motion.PRESS_HOLD_MS)
                        if (reduced) progress.snapTo(1f) else progress.animateTo(1f, Motion.pressGrain())
                    }
                    awaitPointerEventScope {
                        while (true) {
                            val e = awaitPointerEvent(PointerEventPass.Final)
                            if (e.changes.all { !it.pressed } || e.changes.any { it.isConsumed && it.positionChanged() }) break
                        }
                    }
                    spreading.cancel()
                    launch { if (reduced) progress.animateTo(0f, Motion.fade(true)) else progress.animateTo(0f, Motion.pressGrain()) }
                }
            }
        }
        .drawWithContent {
            drawContent()
            val frames = masks
            val k = Stipple.frame(progress.value)
            if (frames != null && k > 0) {
                val path = clipHolder[0] ?: Path().also { p ->
                    when (val o = shape.createOutline(this.size, layoutDirection, this)) {
                        is Outline.Rounded -> p.addRoundRect(o.roundRect)
                        is Outline.Generic -> p.addPath(o.path)
                        is Outline.Rectangle -> p.addRect(o.rect)
                    }
                    clipHolder[0] = p
                }
                clipPath(path) {
                    drawImage(frames[k], dstSize = IntSize(size.width, size.height), filterQuality = FilterQuality.None, colorFilter = tint)
                }
            }
        }
}

/**
 * A feathered glyph from the generated art, [size] square, in [tint]. With [playKey] set, it is written on once whenever the key
 * changes (never at first composition unless [playOnFirst]), strand by strand in [Motion.WRITE_MS]; otherwise it just stands there.
 */
@Composable
fun InkGlyph(art: PenArt, tint: Color, modifier: Modifier = Modifier, size: Dp = 24.dp, playKey: Any? = null, playOnFirst: Boolean = false) {
    val reduced = Syncr.reducedMotion
    val shapes = remember(art) { PenShapes(art) }
    val progress = remember { Animatable(if (playOnFirst && playKey != null && !reduced) 0f else 1f) }
    val first = remember { booleanArrayOf(true) }
    LaunchedEffect(playKey, reduced) {
        val initial = first[0]; first[0] = false
        if (playKey == null || reduced) { progress.snapTo(1f); return@LaunchedEffect }
        if (initial && !playOnFirst) return@LaunchedEffect
        progress.snapTo(0f); progress.animateTo(1f, Motion.written())
    }
    Canvas(modifier.size(size)) {
        val p = progress.value.orDebug()
        scale(this.size.height / PenArtData.HEIGHT, Offset.Zero) {
            if (p >= 1f) for (i in shapes.outlines.indices) drawPath(shapes.of(i, 1f), tint)
            else {
                var start = 0f
                val total = art.strands.sumOf { it.length.toDouble() }.toFloat().coerceAtLeast(0.001f)
                val reached = p * total
                for (i in art.strands.indices) {
                    val len = art.strands[i].length.coerceAtLeast(0.001f)
                    val f = ((reached - start) / len).coerceIn(0f, 1f); start += len
                    if (f <= 0f) break
                    drawPath(shapes.of(i, f), tint)
                }
            }
        }
    }
}

/**
 * Once per app start (flow-v1 H.9): the first time the library has something to show it [startOnce]s the entrance, and only
 * items composed within [WINDOW_MS] of that play it. What scrolls into view later, or comes back after an editor, is simply there.
 */
internal object HomeEntrance {
    private const val WINDOW_MS = 300L
    private var claimed = false
    private var startedAt = 0L
    @Synchronized fun startOnce(): Boolean { if (claimed) return false; claimed = true; startedAt = android.os.SystemClock.uptimeMillis(); return true }
    @Synchronized fun active(): Boolean = claimed && android.os.SystemClock.uptimeMillis() - startedAt < WINDOW_MS
}

/** The state of one item of a first entrance: starts after its stagger, runs [Motion.WRITTEN_IN_MS]; already 1 when [play] is false or motion is reduced. */
@Composable
internal fun rememberEntrance(play: Boolean, index: Int): Animatable<Float, androidx.compose.animation.core.AnimationVector1D> {
    val reduced = Syncr.reducedMotion
    val p = remember { Animatable(if (play && !reduced) 0f else 1f) }
    LaunchedEffect(Unit) { if (play && !reduced) p.animateTo(1f, Motion.writtenIn(false, Motion.staggerMs(index))) }
    return p
}
