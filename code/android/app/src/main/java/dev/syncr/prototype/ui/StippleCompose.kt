package dev.syncr.prototype.ui

import android.graphics.Bitmap
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithCache
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.FilterQuality
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.graphics.ImageBitmap
import dev.syncr.prototype.stipple.Front
import dev.syncr.prototype.stipple.SoftFront
import dev.syncr.prototype.stipple.Stipple
import dev.syncr.prototype.ui.theme.Motion
import dev.syncr.prototype.ui.theme.Syncr
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/**
 * Shows the content only behind a soft front at [progress] (0 nothing, 1 everything), travelling from [front] (the top edge down
 * by default: the companion's reveal): whole behind the front, fading to nothing over its last [SoftFront.SOFT]. The front is a
 * gradient drawn over the content, so a frame costs one draw call and builds nothing. With [ring] set (and a [Front.From]), a
 * very light ring of sonar dots in that colour rides the front's edge until the content has landed (opening a note).
 */
internal fun Modifier.dissolve(front: Front = Front.Down, ring: Color? = null, progress: () -> Float): Modifier =
    this.drawWithContent {
        drawContent()
        val p = StippleDebug.freeze ?: progress()
        if (ring != null && front is Front.From && p > 0f && p < 1f) {
            val axis = SoftFront.axis(front, size.width, size.height)
            drawSonar(ring, Offset(axis.ox, axis.oy), ripple = RING_AT * axis.front(p), hold = 0f, alpha = RING_ALPHA * minOf(1f, (1f - p) * 4f), scale = RING_SIZE)
        }
    }.graphicsLayer { compositingStrategy = if ((StippleDebug.freeze ?: progress()) >= 1f) CompositingStrategy.Auto else CompositingStrategy.Offscreen }
        .drawWithContent {
            val p = StippleDebug.freeze ?: progress()
            when {
                p >= 1f -> drawContent()
                p <= 0f -> Unit
                else -> {
                    drawContent()
                    drawRect(softMask(front, size.width, size.height, p), blendMode = BlendMode.DstIn)
                }
            }
        }

/** The opening ring: at this share of the front's radius, this strong and this large, next to a press. */
private const val RING_AT = 0.9f
private const val RING_ALPHA = 0.3f
private const val RING_SIZE = 0.6f

private val SoftStops = arrayOf(0f to Color.Black, 1f - SoftFront.SOFT to Color.Black, 1f to Color.Transparent)

/** The opacity the soft [front] leaves at [progress], as a brush that keeps what it covers (draw it with `DstIn`). */
private fun softMask(front: Front, w: Float, h: Float, progress: Float): Brush {
    val axis = SoftFront.axis(front, w, h)
    val at = axis.front(progress)
    return if (axis.radial) Brush.radialGradient(*SoftStops, center = Offset(axis.ox, axis.oy), radius = at)
    else Brush.linearGradient(*SoftStops, start = Offset.Zero, end = axis.gradientEnd(at).let { (x, y) -> Offset(x, y) })
}

/** A companion item arriving: dissolves in over [Motion.REVEAL_MS] each time [key] changes to a new value, or shows at once with animations off. */
@Composable
internal fun Modifier.arrives(key: Any?): Modifier {
    val reduced = Syncr.reducedMotion
    val progress = remember(key) { Animatable(if (reduced) 1f else 0f) }
    LaunchedEffect(key, reduced) { if (!reduced) progress.animateTo(1f, Motion.linear(Motion.REVEAL_MS)) }
    return dissolve { progress.value }
}

/** The state of a card that arrives and leaves: dissolves in over [Motion.REVEAL_MS], and back out over [Motion.LEAVE_MS]. */
internal class Presence(private val reduced: Boolean) {
    val progress = Animatable(0f)
    suspend fun arrive() { if (reduced) progress.snapTo(1f) else progress.animateTo(1f, Motion.linear(Motion.REVEAL_MS)) }
    suspend fun leave() { if (reduced) progress.snapTo(0f) else progress.animateTo(0f, Motion.linear(Motion.LEAVE_MS)) }
}

/** Waiting: placeholder lines with a denser band of stipple drifting across them. Still with animations off. */
@Composable
internal fun StippleBand(modifier: Modifier = Modifier, lines: Int = 3) {
    val c = Syncr.colors
    val reduced = Syncr.reducedMotion
    val cellPx = with(LocalDensity.current) { Motion.STIPPLE_CELL_DP.dp.toPx() }
    val phase by rememberInfiniteTransition(label = "drift").animateFloat(0f, 1f,
        Motion.drift(), label = "phase")
    var size by remember { mutableStateOf(IntSize.Zero) }
    var tile by remember { mutableStateOf<androidx.compose.ui.graphics.ImageBitmap?>(null) }
    val lineHeight = 10.dp; val gap = 8.dp
    LaunchedEffect(size) {
        if (size.width < 1) return@LaunchedEffect
        tile = withContext(Dispatchers.Default) {
            val columns = Stipple.columns(size.width.toFloat(), cellPx); val rows = Stipple.rows(size.height.toFloat(), cellPx)
            Bitmap.createBitmap(IntArray(columns * rows) { i -> if (Stipple.threshold(i % columns, i / columns) < Stipple.band((i % columns).toDouble() / columns) * 0.9) -1 else 0 },
                columns, rows, Bitmap.Config.ARGB_8888).asImageBitmap()
        }
    }
    Box(modifier.fillMaxWidth().height((lineHeight + gap) * lines).onSizeChanged { size = it }
        .graphicsLayer { compositingStrategy = CompositingStrategy.Offscreen }
        .drawWithContent {
            val h = lineHeight.toPx(); val g = gap.toPx()
            for (i in 0 until lines) {
                val w = this.size.width * (if (i == lines - 1) 0.55f else 1f - 0.06f * (i % 2))
                drawRoundRect(c.dots, Offset(0f, i * (h + g)), Size(w, h), CornerRadius(h / 2))
            }
            val t = tile ?: return@drawWithContent
            val u = StippleDebug.freeze ?: if (reduced) 0.5f else phase
            // The band crosses the lines once per loop: its tile is as wide as the lines and slides from off the left to off the right.
            val x = ((u * 2f - 1f) * this.size.width).toInt()
            drawImage(t, dstOffset = IntOffset(x, 0), dstSize = IntSize(this.size.width.toInt(), this.size.height.toInt()),
                filterQuality = FilterQuality.None, colorFilter = androidx.compose.ui.graphics.ColorFilter.tint(c.muted, BlendMode.SrcIn), blendMode = BlendMode.SrcAtop)
        })
}

/**
 * A faint stippled paper for a card with nothing on it yet: the house Bayer pattern in the line colour, a little denser
 * towards the bottom edge, so an empty card reads as paper and not as a blank white box. Built once per size.
 */
@Composable
fun Modifier.stippledPaper(color: androidx.compose.ui.graphics.Color = Syncr.colors.lineStrong): Modifier {
    val cell = with(LocalDensity.current) { Motion.STIPPLE_CELL_DP.dp.toPx() }
    return drawWithCache {
        val columns = Stipple.columns(size.width, cell)
        val rows = Stipple.rows(size.height, cell)
        val dots = androidx.compose.ui.graphics.Path()
        val dot = cell * 0.4f
        for (y in 0 until rows) {
            val density = 0.04 + 0.16 * (y.toDouble() / rows)
            for (x in 0 until columns) if (Stipple.threshold(x, y) < density) {
                val cx = (x + 0.5f) * cell; val cy = (y + 0.5f) * cell
                dots.addRect(androidx.compose.ui.geometry.Rect(cx - dot / 2, cy - dot / 2, cx + dot / 2, cy + dot / 2))
            }
        }
        onDrawBehind { drawPath(dots, color.copy(alpha = color.alpha * 0.55f)) }
    }
}
