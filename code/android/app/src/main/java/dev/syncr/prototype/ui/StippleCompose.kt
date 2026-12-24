package dev.syncr.prototype.ui

import androidx.compose.foundation.layout.height
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithCache
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.dp
import dev.syncr.prototype.stipple.Front
import dev.syncr.prototype.stipple.SoftFront
import dev.syncr.prototype.stipple.Stipple
import dev.syncr.prototype.ui.theme.Motion
import dev.syncr.prototype.ui.theme.Syncr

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
