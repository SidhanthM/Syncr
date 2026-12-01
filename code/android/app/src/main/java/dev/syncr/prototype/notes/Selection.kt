package dev.syncr.prototype.notes

import dev.syncr.core.Affine
import dev.syncr.core.SampleChannels
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/*
 * Pure selection geometry (design §8.5). Affine convention matches the core and transformedPoint():
 * x' = a·x + c·y + tx, y' = b·x + d·y + ty.
 */

val IDENTITY = Affine(1.0, 0.0, 0.0, 1.0, 0.0, 0.0)

/** outer ∘ inner: apply [inner] first, then [outer]. */
fun compose(outer: Affine, inner: Affine) = Affine(
    a = outer.a * inner.a + outer.c * inner.b,
    b = outer.b * inner.a + outer.d * inner.b,
    c = outer.a * inner.c + outer.c * inner.d,
    d = outer.b * inner.c + outer.d * inner.d,
    tx = outer.a * inner.tx + outer.c * inner.ty + outer.tx,
    ty = outer.b * inner.tx + outer.d * inner.ty + outer.ty,
)

/** Inverse, or null when singular/non-finite (the core rejects those transforms). */
fun invert(m: Affine): Affine? {
    val det = m.a * m.d - m.b * m.c
    if (!det.isFinite() || abs(det) < 1e-12) return null
    return Affine(m.d / det, -m.b / det, -m.c / det, m.a / det, (m.c * m.ty - m.d * m.tx) / det, (m.b * m.tx - m.a * m.ty) / det)
}

fun isValidTransform(m: Affine) = listOf(m.a, m.b, m.c, m.d, m.tx, m.ty).all { it.isFinite() } && invert(m) != null
fun translation(dx: Double, dy: Double) = Affine(1.0, 0.0, 0.0, 1.0, dx, dy)
fun scaleAbout(s: Double, x: Double, y: Double) = Affine(s, 0.0, 0.0, s, x - s * x, y - s * y)
fun isIdentity(m: Affine, epsilon: Double = 1e-9) = abs(m.a - 1) < epsilon && abs(m.b) < epsilon && abs(m.c) < epsilon &&
    abs(m.d - 1) < epsilon && abs(m.tx) < epsilon && abs(m.ty) < epsilon

typealias Pt = Pair<Float, Float>

/** Even-odd ray casting. Fewer than three vertices encloses nothing. */
fun pointInPolygon(x: Float, y: Float, polygon: List<Pt>): Boolean {
    if (polygon.size < 3) return false
    var inside = false
    var j = polygon.size - 1
    for (i in polygon.indices) {
        val (xi, yi) = polygon[i]; val (xj, yj) = polygon[j]
        if ((yi > y) != (yj > y) && x < (xj - xi) * (y - yi) / (yj - yi) + xi) inside = !inside
        j = i
    }
    return inside
}

/** Lasso rule: a stroke is selected when at least [threshold] of its points (after its transform) are inside. */
fun lassoSelects(samples: SampleChannels, transform: Affine, polygon: List<Pt>, threshold: Float = 0.5f): Boolean =
    polygon.size >= 3 && lassoSelects(samples, transform, LassoHit(polygon), threshold)

/**
 * [lassoSelects] against a prepared lasso, without allocating: at most [LassoHit.MAX_TESTS] of the stroke's points are tested, evenly
 * spread (the rule is a share, so a long stroke needs no more), and the test stops as soon as the share is certain either way.
 */
fun lassoSelects(samples: SampleChannels, transform: Affine, hit: LassoHit, threshold: Float = 0.5f): Boolean {
    val xs = samples.x; val ys = samples.y
    val n = xs.size
    if (n == 0 || hit.isEmpty) return false
    val step = max(1, n / LassoHit.MAX_TESTS)
    val tested = (n - 1) / step + 1
    val need = kotlin.math.ceil(threshold * tested).toInt().coerceAtLeast(1)
    val a = transform.a; val b = transform.b; val c = transform.c; val d = transform.d; val tx = transform.tx; val ty = transform.ty
    var inside = 0
    var seen = 0
    var i = 0
    while (i < n) {
        val sx = xs[i].toDouble(); val sy = ys[i].toDouble()
        if (hit.contains((a * sx + c * sy + tx).toFloat(), (b * sx + d * sy + ty).toFloat())) inside++
        seen++
        if (inside >= need) return true
        if (inside + (tested - seen) < need) return false
        i += step
    }
    return inside >= need
}

/**
 * A lasso polygon made ready for many point tests, the selection's hot path: its bounds for a cheap reject, and its edges in flat arrays
 * bucketed by horizontal band (a scanline grid), so a point is ray-cast against only the edges that cross its band, not all of them.
 * The answer is [pointInPolygon]'s (even-odd).
 */
class LassoHit(polygon: List<Pt>) {
    /** The polygon's bounds, or null when it encloses nothing. */
    val bounds: Bounds? = if (polygon.size >= 3) Bounds.of(polygon) else null
    val isEmpty get() = bounds == null
    private val n = if (bounds == null) 0 else polygon.size
    private val ex = FloatArray(n * 2)
    private val ey = FloatArray(n * 2)
    private val bands = (n / 2).coerceIn(1, 512)
    private val top = bounds?.top ?: 0f
    private val bandHeight = ((bounds?.height ?: 1f) / bands).coerceAtLeast(1e-6f)
    private val bandStart = IntArray(bands + 1)
    private val bandEdges: IntArray

    init {
        for (i in 0 until n) {
            val (x0, y0) = polygon[i]; val (x1, y1) = polygon[(i + 1) % n]
            ex[2 * i] = x0; ey[2 * i] = y0; ex[2 * i + 1] = x1; ey[2 * i + 1] = y1
        }
        // Two passes: count each band's edges, then fill them in (compressed rows).
        for (i in 0 until n) { val (lo, hi) = span(i); for (k in lo..hi) bandStart[k + 1]++ }
        for (k in 0 until bands) bandStart[k + 1] += bandStart[k]
        bandEdges = IntArray(bandStart[bands])
        val fill = bandStart.copyOf()
        for (i in 0 until n) { val (lo, hi) = span(i); for (k in lo..hi) bandEdges[fill[k]++] = i }
    }

    private fun band(y: Float) = ((y - top) / bandHeight).toInt().coerceIn(0, bands - 1)
    private fun span(i: Int): Pair<Int, Int> {
        val y0 = ey[2 * i]; val y1 = ey[2 * i + 1]
        return band(min(y0, y1)) to band(max(y0, y1))
    }

    fun contains(x: Float, y: Float): Boolean {
        val b = bounds ?: return false
        if (x < b.left || x > b.right || y < b.top || y > b.bottom) return false
        val k = band(y)
        var inside = false
        for (j in bandStart[k] until bandStart[k + 1]) {
            val e = bandEdges[j]
            val xi = ex[2 * e]; val yi = ey[2 * e]; val xj = ex[2 * e + 1]; val yj = ey[2 * e + 1]
            if ((yi > y) != (yj > y) && x < (xj - xi) * (y - yi) / (yj - yi) + xi) inside = !inside
        }
        return inside
    }

    companion object {
        /** A stroke's share inside is judged from at most this many of its points. */
        const val MAX_TESTS = 64
    }
}

data class Bounds(val left: Float, val top: Float, val right: Float, val bottom: Float) {
    val width get() = right - left
    val height get() = bottom - top
    fun contains(x: Float, y: Float) = x in left..right && y in top..bottom
    fun inflate(by: Float) = Bounds(left - by, top - by, right + by, bottom + by)
    /** Corners clockwise from top-left. Handle i's anchor is the opposite corner (i + 2) % 4. */
    fun corners(): List<Pt> = listOf(left to top, right to top, right to bottom, left to bottom)
    companion object {
        fun of(points: Iterable<Pt>): Bounds? {
            var l = Float.POSITIVE_INFINITY; var t = Float.POSITIVE_INFINITY
            var r = Float.NEGATIVE_INFINITY; var b = Float.NEGATIVE_INFINITY
            points.forEach { (x, y) -> l = min(l, x); t = min(t, y); r = max(r, x); b = max(b, y) }
            return if (l.isFinite()) Bounds(l, t, r, b) else null
        }
    }
}

fun strokePoints(samples: SampleChannels, transform: Affine): List<Pt> =
    samples.x.indices.map { transformedPoint(samples.x[it], samples.y[it], transform) }

fun transformPolygon(points: List<Pt>, m: Affine) = points.map { (x, y) -> transformedPoint(x, y, m) }

/**
 * Uniform resize from a corner handle: the drag projected onto the anchor→handle diagonal gives the
 * scale factor, clamped to [minScale] so a selection cannot collapse or flip.
 */
fun handleScale(anchor: Pt, handleStart: Pt, handleNow: Pt, minScale: Float = 0.1f, maxScale: Float = 20f): Float {
    val dx = handleStart.first - anchor.first; val dy = handleStart.second - anchor.second
    val length = dx * dx + dy * dy
    if (length < 1e-6f) return 1f
    val projected = ((handleNow.first - anchor.first) * dx + (handleNow.second - anchor.second) * dy) / length
    return projected.coerceIn(minScale, maxScale)
}
