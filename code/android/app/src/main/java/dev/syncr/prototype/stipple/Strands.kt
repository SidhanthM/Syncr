package dev.syncr.prototype.stipple

import dev.syncr.prototype.ui.PenStrand
import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sin
import kotlin.random.Random

/**
 * Feathered lines for the "ink and grain" motion style (flow-v1 A): rules, rounded outlines and uneven dashes made of a few
 * thin, tapered, nearly straight strands that fan at one end and flick a little past corners, the same recipe as the glyphs
 * (`code/shared/brand/generate-pens.py`, `strand()`), applied to any polyline. Pure Kotlin, no Android types: the Compose
 * side and the editor's View canvas both fill the polygons that `PenOutline` builds from these strands.
 *
 * Everything is seeded from a stable id ([seedOf]), so the same thing looks the same every time. Coordinates are in the
 * caller's unit (dp for Compose, pixels for a View); [Look.unit] says how many of them one "grid unit" of the glyph recipe is
 * (the recipe's numbers were tuned on a 24-unit sheet shown about 34 dp tall, so 1.4).
 * Strands come back longest first, ties in the direction of writing (top to bottom, then left to right), which is the order
 * they are drawn on in.
 */
object Strands {
    /** How a line is made. [weight] 1 gives strands 0.4 to 0.8 dp wide at the default unit. */
    class Look(val unit: Float = 1.4f, val weight: Float = 1f, val spread: Float = 1.15f, val reach: Float = 1.55f)

    val DEFAULT = Look()

    /** The most a strand can stray from the line it follows or run past its ends, in grid units (the bound the tests hold it to). */
    const val STRAY_GRID = 4.5f

    /** A stable seed from an id: the same id gives the same strands on every run (FNV-1a). */
    fun seedOf(id: String): Long {
        var h = -3750763034362895579L
        for (c in id) { h = h xor c.code.toLong(); h *= 1099511628211L }
        return h
    }

    /** A horizontal rule from [x0] to [x1] at [y]. */
    fun rule(x0: Float, y: Float, x1: Float, seed: Long, look: Look = DEFAULT): List<PenStrand> =
        polyline(floatArrayOf(x0, y, x1, y), seed, look)

    /** A straight or bent line through [xy] (x, y pairs), as a few strands. */
    fun polyline(xy: FloatArray, seed: Long, look: Look = DEFAULT, strands: Int = strandsFor(length(xy) / look.unit)): List<PenStrand> {
        val rng = Random(seed)
        return ordered(edge(xy, rng, look, strands, over = 0.3f to 1.6f, fan = 0.58f))
    }

    /** A rounded rectangle's outline: four edges that flick past into short corner arcs. */
    fun roundedRect(left: Float, top: Float, width: Float, height: Float, radius: Float, seed: Long, look: Look = DEFAULT): List<PenStrand> {
        val rng = Random(seed)
        val r = min(radius, min(width, height) / 2f)
        val right = left + width; val bottom = top + height
        val out = ArrayList<PenStrand>()
        fun side(x0: Float, y0: Float, x1: Float, y1: Float) {
            val len = hypot(x1 - x0, y1 - y0)
            if (len < look.unit) return
            out += edge(floatArrayOf(x0, y0, x1, y1), rng, look, strandsFor(len / look.unit), over = 0.2f to 1.1f, fan = 0.5f)
        }
        side(left + r, top, right - r, top)
        side(right, top + r, right, bottom - r)
        side(right - r, bottom, left + r, bottom)
        side(left, bottom - r, left, top + r)
        if (r > look.unit) {
            fun corner(cx: Float, cy: Float, a0: Float) {
                val n = 8
                val pts = FloatArray((n + 1) * 2) { i -> val a = (a0 + 90f * (i / 2) / n) * PI.toFloat() / 180f; if (i % 2 == 0) cx + r * cos(a) else cy + r * sin(a) }
                out += edge(pts, rng, look, 2, over = 0.0f to 0.4f, fan = 0.3f)
            }
            corner(right - r, top + r, -90f); corner(right - r, bottom - r, 0f); corner(left + r, bottom - r, 90f); corner(left + r, top + r, 180f)
        }
        return ordered(out)
    }

    /** Uneven dashes along a polyline of x, y pairs: each dash and gap varies by up to a third around [dash] and [gap]. */
    fun dashes(xy: FloatArray, dash: Float, gap: Float, seed: Long, look: Look = DEFAULT): List<PenStrand> {
        val rng = Random(seed)
        val pts = resample(xy, max(look.unit * 0.5f, 0.5f))
        val out = ArrayList<PenStrand>()
        var i = 0
        var on = true
        var acc = 0f
        var target = dash * (0.67f + rng.nextFloat() * 0.66f)
        var from = 0
        while (i < pts.size / 2 - 1) {
            acc += hypot(pts[i * 2 + 2] - pts[i * 2], pts[i * 2 + 3] - pts[i * 2 + 1])
            i++
            if (acc >= target) {
                if (on && i - from >= 3) out += edge(pts.copyOfRange(from * 2, (i + 1) * 2), rng, look, 2, over = 0.0f to 0.6f, fan = 0.34f)
                on = !on; acc = 0f; from = i
                target = (if (on) dash else gap) * (0.67f + rng.nextFloat() * 0.66f)
            }
        }
        if (on && i - from >= 3) out += edge(pts.copyOfRange(from * 2, (i + 1) * 2), rng, look, 2, over = 0.0f to 0.6f, fan = 0.34f)
        return ordered(out)
    }

    /** The perimeter of a rectangle as a closed polyline of x, y pairs (starts top left, goes clockwise), for [dashes]. */
    fun rectPath(left: Float, top: Float, width: Float, height: Float): FloatArray =
        floatArrayOf(left, top, left + width, top, left + width, top + height, left, top + height, left, top)

    fun strandsFor(lengthGrid: Float): Int = if (lengthGrid < 5f) 1 else if (lengthGrid < 40f) 2 else 3

    // ---- the recipe ----

    private fun length(xy: FloatArray): Float {
        var s = 0f
        for (i in 0 until xy.size / 2 - 1) s += hypot(xy[i * 2 + 2] - xy[i * 2], xy[i * 2 + 3] - xy[i * 2 + 1])
        return s
    }

    /** The polyline sampled about every [step] along its length (at least 6 and at most 90 points). */
    internal fun resample(xy: FloatArray, step: Float): FloatArray {
        val total = length(xy)
        val n = (total / step).toInt().coerceIn(6, 90)
        val out = FloatArray((n + 1) * 2)
        var seg = 0; var segStart = 0f
        for (k in 0..n) {
            val d = total * k / n
            while (seg < xy.size / 2 - 2) {
                val l = hypot(xy[seg * 2 + 2] - xy[seg * 2], xy[seg * 2 + 3] - xy[seg * 2 + 1])
                if (segStart + l >= d) break
                segStart += l; seg++
            }
            val l = hypot(xy[seg * 2 + 2] - xy[seg * 2], xy[seg * 2 + 3] - xy[seg * 2 + 1])
            val t = if (l == 0f) 0f else ((d - segStart) / l).coerceIn(0f, 1f)
            out[k * 2] = xy[seg * 2] + (xy[seg * 2 + 2] - xy[seg * 2]) * t
            out[k * 2 + 1] = xy[seg * 2 + 1] + (xy[seg * 2 + 3] - xy[seg * 2 + 1]) * t
        }
        return out
    }

    private fun unit(rng: Random, lo: Float, hi: Float) = lo + (hi - lo) * rng.nextFloat()

    /** [strands] strands along [xy]: the first spans the edge so corners meet, the rest fan and flick. */
    private fun edge(xy: FloatArray, rng: Random, look: Look, strands: Int, over: Pair<Float, Float>, fan: Float): List<PenStrand> {
        val u = look.unit
        val grid = FloatArray(xy.size) { xy[it] / u }
        val pts = resample(grid, 0.5f)
        val pinch = rng.nextInt(2)
        val fanScaled = fan * (if (strands == 1) 0.35f else look.spread)
        return List(strands) { i ->
            val s = strand(pts, rng, look, fanScaled * (if (i == 0) 0.3f else 1f), over, pinch, anchor = i == 0)
            PenStrand(s.length * u, FloatArray(s.xyh.size) { s.xyh[it] * u })
        }
    }

    private fun strand(pts: FloatArray, rng: Random, look: Look, fan: Float, over: Pair<Float, Float>, pinch: Int, anchor: Boolean): PenStrand {
        val count = pts.size / 2
        val n = count - 1
        val tg = tangents(pts)
        val length = length(pts)
        val tight = unit(rng, -fan, fan) * 0.22f; val wide = unit(rng, -fan, fan)
        val j0 = if (pinch == 0) tight else wide; val j1 = if (pinch == 0) wide else tight
        var bow = unit(rng, -fan, fan) * 0.7f + (if (rng.nextBoolean()) 1 else -1) * min(0.3f, length * 0.02f)
        val wave = unit(rng, -fan, fan) * 0.3f * min(1f, length / 9f); val phase = unit(rng, 0f, PI.toFloat())
        bow *= min(1f, length / 6f)
        val cap = max(0.5f, length * 0.38f)
        var o0 = min(cap, unit(rng, over.first, over.second) * look.reach)
        var o1 = min(cap, unit(rng, over.first, over.second) * look.reach)
        if (!anchor && length > 5f && rng.nextFloat() < 0.05f) o0 = -unit(rng, 0.08f, 0.24f) * length      // some strands start late
        if (!anchor && length > 5f && rng.nextFloat() < 0.04f) o1 = -unit(rng, 0.08f, 0.22f) * length      // or stop early
        var core = FloatArray(count * 2)
        for (i in 0 until count) {
            val s = i.toFloat() / n
            val off = j0 + (j1 - j0) * s + bow * sin(PI.toFloat() * s) + wave * sin(2f * PI.toFloat() * s + phase)
            core[i * 2] = pts[i * 2] - tg[i * 2 + 1] * off
            core[i * 2 + 1] = pts[i * 2 + 1] + tg[i * 2] * off
        }
        val t = tangents(core)
        core = if (o0 > 0f) extend(core, t[0], t[1], o0, front = true) else trim(core, -o0, front = true)
        val t2 = tangents(core); val l2 = core.size / 2 - 1
        core = if (o1 > 0f) extend(core, t2[l2 * 2], t2[l2 * 2 + 1], o1, front = false) else trim(core, -o1, front = false)
        val m = core.size / 2 - 1
        val wmax = unit(rng, 0.30f, 0.56f) * look.weight
        val head = unit(rng, 0.10f, 0.22f); val tail = unit(rng, 0.35f, 0.6f)
        val xyh = FloatArray((m + 1) * 3)
        for (i in 0..m) {
            val s = i.toFloat() / m
            val k = Math.pow(min(1f, s / head).toDouble(), 0.7).toFloat() * Math.pow(min(1f, (1f - s) / tail).toDouble(), 0.9).toFloat()
            xyh[i * 3] = core[i * 2]; xyh[i * 3 + 1] = core[i * 2 + 1]; xyh[i * 3 + 2] = max(0.04f, wmax * k) / 2f
        }
        var len = 0f
        for (i in 0 until m) len += hypot(core[i * 2 + 2] - core[i * 2], core[i * 2 + 3] - core[i * 2 + 1])
        return PenStrand(len, xyh)
    }

    private fun tangents(p: FloatArray): FloatArray {
        val n = p.size / 2
        val out = FloatArray(p.size)
        for (i in 0 until n) {
            val a = max(i - 1, 0); val b = min(i + 1, n - 1)
            val dx = p[b * 2] - p[a * 2]; val dy = p[b * 2 + 1] - p[a * 2 + 1]
            val d = hypot(dx, dy).let { if (it == 0f) 1f else it }
            out[i * 2] = dx / d; out[i * 2 + 1] = dy / d
        }
        return out
    }

    /** Runs the line on past one end by [o], three points. */
    private fun extend(c: FloatArray, tx: Float, ty: Float, o: Float, front: Boolean): FloatArray {
        val n = c.size / 2
        val endX = if (front) c[0] else c[(n - 1) * 2]; val endY = if (front) c[1] else c[(n - 1) * 2 + 1]
        val sign = if (front) -1f else 1f
        val extra = FloatArray(6) { i -> val k = (i / 2 + 1) / 3f; if (i % 2 == 0) endX + sign * tx * o * k else endY + sign * ty * o * k }
        return if (front) FloatArray(c.size + 6).also {
            for (k in 0 until 3) { it[k * 2] = extra[(2 - k) * 2]; it[k * 2 + 1] = extra[(2 - k) * 2 + 1] }
            System.arraycopy(c, 0, it, 6, c.size)
        } else c + extra
    }

    /** Drops [need] of length from one end (keeping at least three points). */
    private fun trim(c: FloatArray, need: Float, front: Boolean): FloatArray {
        var from = 0; var to = c.size / 2 - 1; var acc = 0f
        while (to - from > 2 && acc < need) {
            if (front) { acc += hypot(c[from * 2 + 2] - c[from * 2], c[from * 2 + 3] - c[from * 2 + 1]); from++ }
            else { acc += hypot(c[to * 2] - c[to * 2 - 2], c[to * 2 + 1] - c[to * 2 - 1]); to-- }
        }
        return c.copyOfRange(from * 2, (to + 1) * 2)
    }

    /** Longest first; equal lengths (to the nearest 1/16) in the direction of writing. */
    private fun ordered(strands: List<PenStrand>): List<PenStrand> =
        strands.sortedWith(compareBy<PenStrand>({ -Math.round(it.length * 16f) }, { it.xyh[1] }, { it.xyh[0] }))
}
