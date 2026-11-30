package dev.syncr.prototype.notes

import dev.syncr.core.Affine
import dev.syncr.core.SampleChannels
import kotlin.math.hypot

/** Same scalar in both axes: screen = units × scale + (tx, ty). Never stretches canvas ink. */
data class SheetMapping(val scale: Float, val tx: Float, val ty: Float) {
    fun toSheet(x: Float, y: Float) = Pair((x - tx) / scale, (y - ty) / scale)
    fun toScreen(x: Float, y: Float) = Pair(x * scale + tx, y * scale + ty)
    fun navigate(dx: Float, dy: Float, factor: Float, focusX: Float, focusY: Float, range: ClosedFloatingPointRange<Float> = 0.001f..100f): SheetMapping {
        val next = (scale * factor).coerceIn(range)
        val ratio = next / scale
        return SheetMapping(next, focusX - (focusX - tx) * ratio + dx, focusY - (focusY - ty) * ratio + dy)
    }
}

/**
 * Real measured samples only. Reaching a cap cancels the WHOLE gesture, never truncates. On the pen's path, once per sample: the
 * samples go into primitive arrays (grown by doubling up to the cap, never boxed), and are boxed once, into [SampleChannels], when
 * the finished stroke is asked for.
 */
class MeasuredGesture(
    private var mapping: SheetMapping,
    private val limit: Int = 100_000,
    private var hasTilt: Boolean = false,
    private var hasOrientation: Boolean = false,
) {
    private var x = FloatArray(minOf(limit, INITIAL_CAPACITY))
    private var y = FloatArray(x.size)
    private var pressure = FloatArray(x.size)
    /** The stored `UInt`s' bits. */
    private var elapsed = IntArray(x.size)
    private var tilt = if (hasTilt) FloatArray(x.size) else EMPTY
    private var orientation = if (hasOrientation) FloatArray(x.size) else EMPTY
    private var count = 0
    private var start = 0L
    private var lastMs = 0L

    var cancelled = false
        private set

    /** How many samples fit before the arrays grow again (for tests). */
    internal val capacity: Int get() = x.size

    /** Adds one screen-space sample. Returns false, cancelling everything, on a cap or invalid input. */
    fun add(screenX: Float, screenY: Float, p: Float, time: Long, t: Float = 0f, o: Float = 0f): Boolean {
        if (cancelled) return false
        val invalid = !screenX.isFinite() || !screenY.isFinite() || !p.isFinite() ||
            (hasTilt && !t.isFinite()) || (hasOrientation && !o.isFinite())
        if (count == limit || invalid) {
            cancel()
            return false
        }
        if (count == 0) start = time
        val ms = time - start
        // Elapsed time must fit the stored UInt and never go backwards.
        if (ms < 0 || ms > UInt.MAX_VALUE.toLong() || lastMs > ms) {
            cancel()
            return false
        }
        if (count == x.size) grow()
        val i = count
        // [SheetMapping.toSheet]'s arithmetic, without its Pair.
        x[i] = (screenX - mapping.tx) / mapping.scale
        y[i] = (screenY - mapping.ty) / mapping.scale
        pressure[i] = p.coerceIn(0f, 1f)
        elapsed[i] = ms.toInt()
        if (hasTilt) tilt[i] = t.coerceIn(0f, HALF_PI)
        if (hasOrientation) orientation[i] = o.coerceIn(-PI, PI)
        lastMs = ms
        count = i + 1
        return true
    }

    private fun grow() {
        val next = minOf(limit, maxOf(1, x.size * 2))
        x = x.copyOf(next); y = y.copyOf(next); pressure = pressure.copyOf(next); elapsed = elapsed.copyOf(next)
        // A channel this gesture lacks keeps its array as it is; [reset] sizes it again if a later gesture has the channel.
        if (hasTilt) tilt = tilt.copyOf(next)
        if (hasOrientation) orientation = orientation.copyOf(next)
    }

    fun cancel() {
        cancelled = true
        count = 0
    }

    /**
     * Starts a new gesture in the same arrays, so a view keeps one gesture and a pen-down allocates nothing once they have grown.
     * What [channels] handed out earlier is a copy and is not touched.
     */
    fun reset(mapping: SheetMapping, hasTilt: Boolean, hasOrientation: Boolean) {
        this.mapping = mapping
        this.hasTilt = hasTilt
        this.hasOrientation = hasOrientation
        if (hasTilt && tilt.size != x.size) tilt = FloatArray(x.size)
        if (hasOrientation && orientation.size != x.size) orientation = FloatArray(x.size)
        count = 0
        lastMs = 0L
        cancelled = false
    }

    fun channels(): SampleChannels? {
        if (cancelled || count == 0) return null
        val n = count
        return SampleChannels(
            List(n) { x[it] },
            List(n) { y[it] },
            List(n) { pressure[it] },
            List(n) { elapsed[it].toUInt() },
            if (hasTilt) List(n) { tilt[it] } else null,
            if (hasOrientation) List(n) { orientation[it] } else null,
        )
    }

    private companion object {
        /** About two seconds of a 240 Hz pen before the first growth. */
        const val INITIAL_CAPACITY = 512
        val EMPTY = FloatArray(0)
        val HALF_PI = (Math.PI / 2).toFloat()
        val PI = Math.PI.toFloat()
    }
}

fun transformedPoint(x: Float, y: Float, affine: Affine): Pair<Float, Float> = Pair(
    (affine.a * x + affine.c * y + affine.tx).toFloat(),
    (affine.b * x + affine.d * y + affine.ty).toFloat())

fun hitsStroke(x: Float, y: Float, radius: Float, samples: SampleChannels, affine: Affine): Boolean {
    var previous: Pair<Float, Float>? = null
    samples.x.indices.forEach { index ->
        val point = transformedPoint(samples.x[index], samples.y[index], affine)
        if (distanceToSegment(x, y, previous ?: point, point) <= radius) return true
        previous = point
    }
    return false
}

/**
 * Whether the eraser's sweep from [a] to [b] passes within [radius] of the stroke's polyline, placed by
 * [affine]. On the pen's path, once per sample per nearby stroke, so it allocates nothing.
 */
fun hitsSweep(a: Pair<Float, Float>, b: Pair<Float, Float>, radius: Float, samples: SampleChannels, affine: Affine): Boolean {
    val ax = a.first; val ay = a.second; val bx = b.first; val by = b.second
    val ma = affine.a.toFloat(); val mb = affine.b.toFloat(); val mc = affine.c.toFloat()
    val md = affine.d.toFloat(); val tx = affine.tx.toFloat(); val ty = affine.ty.toFloat()
    val xs = samples.x; val ys = samples.y
    val r2 = radius * radius
    var cx = 0f; var cy = 0f
    for (i in xs.indices) {
        val sx = xs[i]; val sy = ys[i]
        val dx = ma * sx + mc * sy + tx
        val dy = mb * sx + md * sy + ty
        if (i == 0) { cx = dx; cy = dy }
        val crosses = crossOf(ax, ay, bx, by, cx, cy) * crossOf(ax, ay, bx, by, dx, dy) < 0 &&
            crossOf(cx, cy, dx, dy, ax, ay) * crossOf(cx, cy, dx, dy, bx, by) < 0
        if (crosses || squaredDistanceToSegment(ax, ay, cx, cy, dx, dy) <= r2 || squaredDistanceToSegment(bx, by, cx, cy, dx, dy) <= r2 ||
            squaredDistanceToSegment(cx, cy, ax, ay, bx, by) <= r2 || squaredDistanceToSegment(dx, dy, ax, ay, bx, by) <= r2) return true
        cx = dx; cy = dy
    }
    return false
}

private fun crossOf(px: Float, py: Float, qx: Float, qy: Float, rx: Float, ry: Float) = (qx - px) * (ry - py) - (qy - py) * (rx - px)

private fun squaredDistanceToSegment(x: Float, y: Float, ax: Float, ay: Float, bx: Float, by: Float): Float {
    val dx = bx - ax; val dy = by - ay
    val length = dx * dx + dy * dy
    val t = if (length == 0f) 0f else (((x - ax) * dx + (y - ay) * dy) / length).coerceIn(0f, 1f)
    val ex = x - ax - t * dx; val ey = y - ay - t * dy
    return ex * ex + ey * ey
}

fun distanceToSegment(x: Float, y: Float, a: Pair<Float, Float>, b: Pair<Float, Float>): Float {
    val dx = b.first - a.first
    val dy = b.second - a.second
    val length = dx * dx + dy * dy
    val t = if (length == 0f) 0f else (((x - a.first) * dx + (y - a.second) * dy) / length).coerceIn(0f, 1f)
    return hypot(x - a.first - t * dx, y - a.second - t * dy)
}
