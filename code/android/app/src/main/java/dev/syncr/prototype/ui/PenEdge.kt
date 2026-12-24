package dev.syncr.prototype.ui

import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithCache
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.translate
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlin.math.PI
import kotlin.math.ceil
import kotlin.math.cos
import kotlin.math.hypot
import kotlin.math.roundToInt
import kotlin.math.sin

/* The edge that makes a button Syncr's: dots for a button, the pen's line for the one you probably want. Numbers are dp. */

/** A button's drawn height, its words' size and the space beside them. The touch box round it stays 48 dp. */
internal data class EdgeSize(val height: Dp, val text: TextUnit, val side: Dp)

internal val RegularButton = EdgeSize(34.dp, 14.sp, 16.dp)
internal val SettingsButton = EdgeSize(28.dp, 12.5.sp, 12.dp)
/** A choice inside one dotted edge. */
internal val PickButton = EdgeSize(24.dp, 12.sp, 9.dp)
internal val LocalEdgeSize = staticCompositionLocalOf { RegularButton }

internal enum class Edge { NONE, DOTS, LINE }

private const val DOT_PITCH = 4.4f
internal const val DOT_WIDTH = 1.35f
private const val LINE_WIDTH = 1.7f
private const val CORNER = 17f

/** The space between dots on a closed edge [length] long: near 4.4, and a whole number of them, so no seam shows. */
internal fun dotPitch(length: Float): Float = length / maxOf(1, (length / DOT_PITCH).roundToInt())

/**
 * Points about 1 apart round a [w] by [h] box with rounded corners, as x, y pairs: from the bottom edge near the right,
 * clockwise, to where it began and [past] beyond. Bowed a little, as a hand draws it.
 */
internal fun penLoop(w: Float, h: Float, past: Float = 0f): FloatArray {
    val inset = 0.8f
    val x1 = w - inset; val y1 = h - inset
    val r = minOf((x1 - inset) / 2, (y1 - inset) / 2, CORNER)
    val start = maxOf(inset + r, x1 - r - minOf(10f, w * 0.12f))
    val out = ArrayList<Float>()
    fun add(x: Float, y: Float) {
        val u = (x / w - 0.5f) * 2
        out.add(x); out.add(y + (if (y < h / 2) -0.6f else 0.6f) * (1 - u * u))
    }
    fun line(ax: Float, ay: Float, bx: Float, by: Float) {
        val n = ceil(hypot(bx - ax, by - ay)).toInt()
        for (i in 0 until n) add(ax + (bx - ax) * i / n, ay + (by - ay) * i / n)
    }
    /** A quarter turn clockwise on screen from [from] quarters (0 is to the right, 1 is down). */
    fun corner(cx: Float, cy: Float, from: Int) {
        val n = ceil(r * PI / 2).toInt()
        for (i in 0 until n) {
            val a = (from + i.toDouble() / n) * PI / 2
            add(cx + r * cos(a).toFloat(), cy + r * sin(a).toFloat())
        }
    }
    line(start, y1, inset + r, y1)
    corner(inset + r, y1 - r, 1)
    line(inset, y1 - r, inset, inset + r)
    corner(inset + r, inset + r, 2)
    line(inset + r, inset, x1 - r, inset)
    corner(x1 - r, inset + r, 3)
    line(x1, inset + r, x1, y1 - r)
    corner(x1 - r, y1 - r, 0)
    line(x1 - r, y1, start - past, y1)
    add(start - past, y1)
    return out.toFloatArray()
}

/**
 * The pen's line along [loop] as the outline of one filled shape, x, y pairs: thin at both ends, a little heavier going
 * down, and its tail lifted inward so it is seen passing its own start.
 */
internal fun penLine(loop: FloatArray, width: Float = LINE_WIDTH): FloatArray {
    val n = loop.size / 2
    fun smooth(v: Float): Float { val t = v.coerceIn(0f, 1f); return t * t * (3 - 2 * t) }
    fun x(i: Int) = loop[i * 2]
    fun y(i: Int) = loop[i * 2 + 1] - smooth((i / (n - 1f) - 0.9f) / 0.1f) * 2.1f
    val out = FloatArray(n * 4)
    for (i in 0 until n) {
        val a = maxOf(0, i - 1); val b = minOf(n - 1, i + 1)
        val dx = x(b) - x(a); val dy = y(b) - y(a)
        val d = hypot(dx, dy).coerceAtLeast(0.0001f)
        val f = i / (n - 1f)
        val lift = minOf(smooth(f / 0.07f), smooth((1 - f) / 0.1f))
        val half = width * (0.95f + 0.22f * dy / d) * (0.25f + 0.75f * lift) / 2
        val nx = -dy / d * half; val ny = dx / d * half
        out[i * 2] = x(i) + nx; out[i * 2 + 1] = y(i) + ny
        // The other side runs backwards, so the two halves make one outline.
        val back = (2 * n - 1 - i) * 2
        out[back] = x(i) - nx; out[back + 1] = y(i) - ny
    }
    return out
}

/** A dotted edge of a [w] by [h] box for a canvas that is not Compose's: the loop, and the space between its dots. */
internal fun penDots(w: Float, h: Float): Pair<FloatArray, Float> = penLoop(w, h).let { it to dotPitch(lengthOf(it)) }

private fun pathOf(points: FloatArray, scale: Float) = Path().apply {
    moveTo(points[0] * scale, points[1] * scale)
    for (i in 2 until points.size step 2) lineTo(points[i] * scale, points[i + 1] * scale)
    close()
}

private fun lengthOf(loop: FloatArray): Float {
    var length = 0f
    for (i in 2 until loop.size step 2) length += hypot(loop[i] - loop[i - 2], loop[i + 1] - loop[i - 1])
    return length
}

/**
 * Draws [edge] round this box, [inset] in from its top and bottom. [closed], 0 to 1, draws the dots closing into a line;
 * it is read while drawing, so a press redraws nothing else.
 */
internal fun Modifier.penEdge(edge: Edge, color: Color, inset: Dp = 0.dp, closed: () -> Float = { 0f }): Modifier =
    if (edge == Edge.NONE) this else drawWithCache {
        val top = inset.toPx()
        val w = size.width / density
        val h = (size.height - 2 * top) / density
        if (edge == Edge.LINE) {
            val line = pathOf(penLine(penLoop(w, h, past = 1f)), density)
            onDrawBehind { translate(top = top) { drawPath(line, color) } }
        } else {
            val loop = penLoop(w, h)
            val path = pathOf(loop, density)
            val pitch = dotPitch(lengthOf(loop)) * density
            onDrawBehind {
                val k = closed()
                // A dash of almost no length with round ends is a dot; grown to the pitch, the dots are a line.
                val on = maxOf(0.01f, pitch * k)
                translate(top = top) {
                    drawPath(path, color, style = Stroke(DOT_WIDTH.dp.toPx(), cap = StrokeCap.Round, join = StrokeJoin.Round,
                        pathEffect = if (k >= 1f) null else PathEffect.dashPathEffect(floatArrayOf(on, pitch - on))))
                }
            }
        }
    }
