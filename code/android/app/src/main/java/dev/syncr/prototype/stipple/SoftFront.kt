package dev.syncr.prototype.stipple

import kotlin.math.hypot
import kotlin.math.max

/**
 * The soft front: a front travels from its origin past the far corner; behind it everything shows, and over the last [SOFT] of
 * the distance travelled content fades out. Pure.
 */
internal object SoftFront {
    /** The front runs this far past the far corner, so the soft edge has left by the end. */
    const val OVERSHOOT = 1.3f
    /** The share of the front's travelled distance, nearest its edge, over which things fade out. */
    const val SOFT = 0.23f

    /**
     * Where a front starts and how distance is measured: [radial] from ([ox], [oy]), others along ([dx], [dy]) from the
     * top-left. [far] is the largest distance of any point in the bounds.
     */
    class Axis(val radial: Boolean, val ox: Float, val oy: Float, val dx: Float, val dy: Float, val far: Float) {
        fun reach(x: Float, y: Float): Float = if (radial) hypot(x - ox, y - oy) else x * dx + y * dy

        /** Where the front is at progress [p] (0..1), in the same units as [reach]. */
        fun front(p: Float): Float = p.coerceIn(0f, 1f) * OVERSHOOT * far

        /**
         * The end of a top-left linear gradient with stops 0 to 1 of [front]: a point at [reach] is at `reach / front` (a
         * gradient projects onto `end` over `|end|²`).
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
