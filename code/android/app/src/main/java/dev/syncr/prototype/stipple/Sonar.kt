package dev.syncr.prototype.stipple

import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.exp
import kotlin.math.sqrt

/**
 * The sonar grid (brand-handwritten M2, the design page's `sonarDots()`): dots on a fixed pitch answer a touch. One ripple
 * leaves the finger and crosses the pressed shape's diagonal in [CROSS_MS]; a dot swells as it passes, then settles by its
 * distance from the finger, largest under it. Pure: the drawing code asks for each dot's value, size and opacity.
 * Distances here (d, ripple, band, diag) are all in one unit; the sizes are in dp.
 */
internal object Sonar {
    const val PITCH_DP = 7f
    /** The ripple's reach on either side of its radius. */
    const val BAND_DP = 15f
    /** The ripple crosses the pressed shape's diagonal in this long. */
    const val CROSS_MS = 320
    /** Nothing is drawn for a dot weaker than this. */
    const val FLOOR = 0.04f
    /** How much of the ripple stays behind it as settled dots, under a press. */
    const val SETTLED = 0.8f

    /** Where the ripple is [ms] after it left the finger, for a shape [diag] across, crossing it in [crossMs]. */
    fun ripple(ms: Float, diag: Float, crossMs: Int = CROSS_MS): Float = ms / crossMs * diag

    /** When the ripple has passed every dot of a shape [diag] across, so the animation can end. */
    fun endMs(diag: Float, band: Float, crossMs: Int = CROSS_MS): Float = crossMs * (diag + 2f * band) / maxOf(1f, diag)

    /**
     * The strength (0..1, 0 below [FLOOR]) of a dot [d] from the finger: the larger of the ripple (a bump of width [band] at
     * [ripple]) and, behind it, [hold] times a settled value that falls with distance over 0.28 of [diag]. An infinite [ripple]
     * is no ripple at all: the settled dots alone (reduced motion). A [hold] of 0 is the ripple alone (the opening ring).
     */
    fun value(d: Float, ripple: Float, hold: Float, diag: Float, band: Float): Float {
        val off = abs(d - ripple)
        val wave = if (off > 2f * band) 0f else exp(-(off / band) * (off / band))
        val settled = if (d < ripple && hold > 0f) hold * exp(-d / (0.28f * maxOf(1f, diag))) else 0f
        val v = maxOf(wave, settled)
        return if (v < FLOOR) 0f else v
    }

    fun radiusDp(v: Float): Float = 0.45f + 1.8f * v
    fun alpha(v: Float): Float = 0.16f + 0.6f * v

    /**
     * Calls [dot] for the points of a [pitch] grid over [w] by [h] (the first at half a pitch in) that lie between [inner] and
     * [outer] from ([ox], [oy]), visiting only the rows and the spans of each row that ring reaches, so a frame costs what it draws.
     * An [inner] of 0 or less is the whole disc; an infinite [outer] the whole grid.
     */
    inline fun forEachDot(w: Float, h: Float, pitch: Float, ox: Float, oy: Float, inner: Float, outer: Float, dot: (x: Float, y: Float) -> Unit) {
        if (outer < 0f) return
        val half = pitch / 2
        var row = maxOf(0, ceil((oy - outer - half) / pitch).toInt())
        while (true) {
            val y = half + row * pitch
            if (y >= h || y > oy + outer) break
            val dy = y - oy
            val reach = sqrt(maxOf(0f, outer * outer - dy * dy))
            val hole = if (abs(dy) < inner) sqrt(inner * inner - dy * dy) else -1f
            // One span across the disc, or two either side of the hole.
            var side = 0
            while (side < 2) {
                val from = if (side == 0) ox - reach else ox + hole
                val to = if (hole < 0f || side == 1) ox + reach else ox - hole
                var column = maxOf(0, ceil((from - half) / pitch).toInt())
                while (true) {
                    val x = half + column * pitch
                    if (x >= w || x > to) break
                    dot(x, y)
                    column++
                }
                if (hole < 0f) break
                side++
            }
            row++
        }
    }
}
