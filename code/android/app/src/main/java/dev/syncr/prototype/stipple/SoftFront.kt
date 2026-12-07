package dev.syncr.prototype.stipple

import kotlin.math.hypot
import kotlin.math.max

/**
 * The soft front (brand-handwritten M1, the design page's `softFront()`): what the stepped stipple used to do for every reveal. A
 * front travels from its origin to past the far corner; behind it everything is fully shown, and over the last [SOFT] of the
 * distance it has travelled the content fades to nothing. Same origin, direction and timing as before; only the edge is soft.
 * Pure: the drawing code asks where the front is and what to do with a point.
 */
internal object SoftFront {
    /** The front runs this far past the far corner, so the soft edge has left by the end. */
    const val OVERSHOOT = 1.3f
    /** The share of the front's travelled distance, nearest its edge, over which things fade out. */
    const val SOFT = 0.23f

    /**
     * Where a front starts and how a point's distance along it is measured. [radial] fronts measure from ([ox], [oy]); the others
     * measure along ([dx], [dy]) from the top-left corner. [far] is the largest distance any point of the bounds has.
     */
    class Axis(val radial: Boolean, val ox: Float, val oy: Float, val dx: Float, val dy: Float, val far: Float) {
        fun reach(x: Float, y: Float): Float = if (radial) hypot(x - ox, y - oy) else x * dx + y * dy

        /** Where the front is at progress [p] (0..1), in the same units as [reach]. */
        fun front(p: Float): Float = p.coerceIn(0f, 1f) * OVERSHOOT * far

        /**
         * The end of a linear gradient from the top-left corner whose stops sit at 0 to 1 of [front]: a point at [reach] is at
         * `reach / front` along it. (A gradient places a point at its projection on `end` over `|end|²`.)
         */
        fun gradientEnd(front: Float): Pair<Float, Float> { val c = front / (dx * dx + dy * dy); return dx * c to dy * c }
    }

    fun axis(front: Front, w: Float, h: Float): Axis = when (front) {
        Front.Down -> Axis(false, 0f, 0f, 0f, 1f, max(1f, h))
        Front.Writing -> Axis(false, 0f, 0f, 1f, 0.35f, max(1f, w + 0.35f * h))
        is Front.From -> {
            val ox = front.x.coerceIn(0f, 1f) * w; val oy = front.y.coerceIn(0f, 1f) * h
            Axis(true, ox, oy, 0f, 0f, max(1f, max(max(hypot(ox, oy), hypot(w - ox, oy)), max(hypot(ox, h - oy), hypot(w - ox, h - oy)))))
        }
    }

    /** How much of a point [reach] away shows when the front has got to [front]: 1 well behind it, 0 at and past it. */
    fun alpha(reach: Float, front: Float): Float = if (front <= 0f) 0f else ((front - reach) / (SOFT * front)).coerceIn(0f, 1f)

    /** [alpha] of the point ([x], [y]) in bounds [w] by [h] at progress [p]. */
    fun alphaAt(front: Front, w: Float, h: Float, x: Float, y: Float, p: Float): Float =
        axis(front, w, h).let { alpha(it.reach(x, y), it.front(p)) }
}
