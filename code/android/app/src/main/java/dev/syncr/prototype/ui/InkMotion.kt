package dev.syncr.prototype.ui

import androidx.compose.animation.core.Animatable
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.size
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.composed
import androidx.compose.ui.draw.drawWithCache
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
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
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.Dp
import kotlin.math.hypot
import androidx.compose.ui.unit.dp
import dev.syncr.prototype.stipple.Front
import dev.syncr.prototype.stipple.Sonar
import dev.syncr.prototype.stipple.Strands
import dev.syncr.prototype.ui.theme.Motion
import dev.syncr.prototype.ui.theme.Syncr
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/*
 * "Ink and grain" (flow-v1 A), without the grain since brand-handwritten M1: lines are written, surfaces arrive behind a soft front.
 *  - A line (glyph, outline, rule) appears by being written strand by strand, longest first, and leaves by fading.
 *  - A surface (card, sheet, menu, thumbnail) appears and leaves behind a soft front from a Front; a pressed state is the sonar grid.
 * Nothing here loops, bounces or plays twice for one cause; with reduced motion everything is simply there.
 */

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

/** A thumbnail or other surface arriving later than its card: it comes in once behind a soft front, from the writing direction, when [ready] turns true. No layer once it is in. */
@Composable
internal fun Modifier.revealsWhenReady(ready: Boolean, front: Front = Front.Writing): Modifier {
    val reduced = Syncr.reducedMotion
    val p = remember { Animatable(if (ready) 1f else 0f) }
    val running by remember(p) { androidx.compose.runtime.derivedStateOf { p.value < 1f } }
    LaunchedEffect(ready) { if (ready && p.value < 1f) { if (reduced) p.snapTo(1f) else p.animateTo(1f, Motion.softFront()) } }
    return if (running) dissolve(front) { p.value } else this
}

/**
 * The sonar grid under a finger (brand-handwritten M2): after [Motion.PRESS_HOLD_MS] one ripple leaves the touch point and crosses
 * the shape's diagonal in [Sonar.CROSS_MS], dots swelling as it passes and settling largest under the finger. It fades over
 * [Motion.SONAR_FADE_MS] on release, never leaves [shape], never takes the touch, and a touch that turns into a scroll cancels it.
 * With reduced motion the settled dots appear and fade, with no ripple. Apply above the item's click handling. [crossMs] is how long
 * the ripple takes to cross the shape (a note's picture under a held finger crosses before its fan opens).
 */
@Composable
internal fun Modifier.pressSonar(shape: Shape = RectangleShape, ink: Color = Syncr.colors.ink, enabled: Boolean = true, crossMs: Int = Sonar.CROSS_MS,
    toFarthest: Boolean = false): Modifier = composed {
    // With [toFarthest] the ripple's speed is set by the corner farthest from the finger, so it leaves the shape exactly at
    // [crossMs] wherever the press lands (a note's fan opens then); otherwise by the diagonal, as everywhere else.
    fun reach(o: Offset, w: Float, h: Float) =
        if (toFarthest) maxOf(hypot(o.x, o.y), hypot(w - o.x, o.y), hypot(o.x, h - o.y), hypot(w - o.x, h - o.y)) else hypot(w, h)
    val reduced = Syncr.reducedMotion
    val density = LocalDensity.current.density
    val elapsed = remember { Animatable(0f) } // ms since the ripple left the finger
    val shown = remember { Animatable(0f) } // how much of the sonar shows: 1 while held, then fading
    var origin by remember { mutableStateOf(Offset.Zero) }
    // The dots are lit and put out from the composition: a press whose handler is torn down midway still ends them.
    val scope = rememberCoroutineScope()
    this.pointerInput(enabled, reduced) {
        if (!enabled) return@pointerInput
        kotlinx.coroutines.coroutineScope {
            while (true) {
                val down = awaitPointerEventScope { awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial) }
                origin = down.position
                val far = reach(down.position, size.width.toFloat(), size.height.toFloat())
                val spreading = scope.launch {
                    delay(Motion.PRESS_HOLD_MS)
                    elapsed.snapTo(0f); shown.snapTo(1f)
                    if (!reduced) { val end = Sonar.endMs(far, Sonar.BAND_DP * density, crossMs); elapsed.animateTo(end, Motion.linear(end.toInt())) }
                }
                try {
                    awaitPointerEventScope {
                        while (true) {
                            val e = awaitPointerEvent(PointerEventPass.Final)
                            if (e.changes.all { !it.pressed } || e.changes.any { it.isConsumed && it.positionChanged() }) break
                        }
                    }
                } finally {
                    spreading.cancel()
                    scope.launch { shown.animateTo(0f, Motion.sonarFade(reduced)) }
                }
            }
        }
    }.drawWithCache {
        val clip = Path().also { p ->
            when (val o = shape.createOutline(size, layoutDirection, this)) {
                is Outline.Rounded -> p.addRoundRect(o.roundRect)
                is Outline.Generic -> p.addPath(o.path)
                is Outline.Rectangle -> p.addRect(o.rect)
            }
        }
        onDrawWithContent {
            drawContent()
            val alpha = shown.value
            if (alpha > 0f) clipPath(clip) {
                drawSonar(ink, origin, if (reduced) Float.POSITIVE_INFINITY else Sonar.ripple(elapsed.value, reach(origin, size.width, size.height), crossMs), Sonar.SETTLED, alpha)
            }
        }
    }
}

/**
 * The sonar's dots over this scope's bounds: a [Sonar.PITCH_DP] grid, each dot sized and faded by its [Sonar.value] for a ripple
 * at [ripple] px from [origin], times [alpha] and ([scale] for the radius). Only the dots the ripple can light are visited (the
 * band round it, and with [hold] everything behind it). No allocation: one pass, one draw call per dot.
 */
internal fun DrawScope.drawSonar(ink: Color, origin: Offset, ripple: Float, hold: Float, alpha: Float, scale: Float = 1f) {
    if (alpha <= 0f) return
    val pitch = Sonar.PITCH_DP * density; val band = Sonar.BAND_DP * density
    val diag = hypot(size.width, size.height)
    Sonar.forEachDot(size.width, size.height, pitch, origin.x, origin.y, if (hold > 0f) 0f else ripple - 2f * band, ripple + 2f * band) { x, y ->
        val v = Sonar.value(hypot(x - origin.x, y - origin.y), ripple, hold, diag, band)
        if (v > 0f) drawCircle(ink.copy(alpha = ink.alpha * alpha * Sonar.alpha(v)), Sonar.radiusDp(v) * scale * density, Offset(x, y))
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
            else PenDrawOn.strokeFractions(art, p).forEachIndexed { i, f -> if (f > 0f) drawPath(shapes.of(i, f), tint) }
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

/** The state of an item of a first entrance: runs [Motion.WRITTEN_IN_MS]; already 1 when [play] is false or motion is reduced. */
@Composable
internal fun rememberEntrance(play: Boolean): Animatable<Float, androidx.compose.animation.core.AnimationVector1D> {
    val reduced = Syncr.reducedMotion
    val p = remember { Animatable(if (play && !reduced) 0f else 1f) }
    LaunchedEffect(Unit) { if (play && !reduced) p.animateTo(1f, Motion.writtenIn()) }
    return p
}
