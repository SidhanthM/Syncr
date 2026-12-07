package dev.syncr.prototype.notes

import android.view.View
import androidx.core.graphics.Insets
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.hypot
import kotlin.math.min
import kotlin.math.sin

/**
 * The fan (brand-handwritten F0, the design page's `fan()`): options on an arc round a point, opened by a long-press on a note and
 * by the S Pen's button. Slide toward one and let go. Pure geometry in view pixels; [density] turns the dp numbers into pixels.
 * [open] lays the options out for a point and a view; the [Layout] it returns answers where each disc is and which one a finger or
 * pen at some place aims at.
 */
class Fan(density: Float) {
    private val d = density
    /** From the point to each disc's centre. */
    val radius = 92f * d
    /** A disc's radius (the disc is 44 dp across). */
    val disc = 22f * d
    /** Nearer than this to the point, nothing is aimed at. */
    val deadZone = 24f * d

    /** One disc: its centre and the direction it lies in from the point (radians, y down). */
    class Slot(val x: Float, val y: Float, val angle: Float)

    /**
     * Where [count] options go round ([x], [y]) in a view of [width] by [height]: [STEP_DEG] apart, never over [ARC_DEG] across,
     * opening above the point. If a disc would leave the safe area (measured inside the system [bars] over the view) it turns to the
     * first of [DIRECTIONS] where none does; if none is clear, to the one that leaves least outside.
     */
    fun open(x: Float, y: Float, count: Int, width: Float, height: Float, bars: Insets = Insets.NONE): Layout {
        val step = min(STEP_DEG, ARC_DEG / maxOf(1, count - 1)) * PI.toFloat() / 180f
        var best: List<Slot> = emptyList()
        var least = Float.MAX_VALUE
        for (dir in DIRECTIONS) {
            val centre = dir * PI.toFloat() / 180f
            val slots = List(count) { i ->
                val a = centre + (i - (count - 1) / 2f) * step
                Slot(x + cos(a) * radius, y + sin(a) * radius, a)
            }
            val outside = slots.sumOf { outside(it, width, height, bars).toDouble() }.toFloat()
            if (outside < least) { least = outside; best = slots }
            if (outside == 0f) break
        }
        return Layout(x, y, best)
    }

    /** How far past the safe area the disc's centre is (0 when inside it). */
    private fun outside(s: Slot, width: Float, height: Float, bars: Insets): Float =
        maxOf(0f, bars.left + SIDE_DP * d - s.x) + maxOf(0f, s.x - (width - bars.right - SIDE_DP * d)) +
            maxOf(0f, bars.top + TOP_DP * d - s.y) + maxOf(0f, s.y - (height - bars.bottom - BOTTOM_DP * d))

    /** An opened fan: the point it is round and where its discs are. */
    inner class Layout(val x: Float, val y: Float, val slots: List<Slot>) {
        /**
         * The disc a finger or pen at ([px], [py]) aims at: by direction, not distance. None (-1, the middle) within [deadZone]
         * of the point, and none when no disc lies within [AIM_RAD] of that direction; else the nearest, the first on a tie.
         */
        fun aim(px: Float, py: Float): Int {
            val dx = px - x; val dy = py - y
            if (hypot(dx, dy) <= deadZone) return -1
            val a = atan2(dy, dx)
            var best = -1; var least = AIM_RAD
            slots.forEachIndexed { i, s ->
                val off = abs(atan2(sin(a - s.angle), cos(a - s.angle)))
                if (off < least) { least = off; best = i }
            }
            return best
        }

        /** Whether ([px], [py]) is on the fan (a disc's reach from the point), not away from it. */
        fun reaches(px: Float, py: Float): Boolean = hypot(px - x, py - y) <= radius + disc
    }

    companion object {
        /** The angle between neighbours, and the widest the whole arc may be (degrees). */
        const val STEP_DEG = 38f
        const val ARC_DEG = 170f
        /** How near (radians) a disc must lie to the aimed direction to be aimed at. */
        const val AIM_RAD = 0.5f
        /** The direction of the arc's middle, in the order tried: up, up-right, up-left, right, left, down-right, down-left, down. */
        val DIRECTIONS = floatArrayOf(-90f, -45f, -135f, 0f, 180f, 45f, 135f, 90f)
        /** The safe area for a disc's centre, in dp from each edge. */
        const val SIDE_DP = 34f
        const val TOP_DP = 24f
        const val BOTTOM_DP = 38f
    }
}

/** [Fan.open] over the whole of [view], clear of the system bars and the camera's cutout that lie over it. */
fun Fan.openIn(view: View, x: Float, y: Float, count: Int): Fan.Layout =
    open(x, y, count, view.width.toFloat(), view.height.toFloat(), ViewCompat.getRootWindowInsets(view)
        ?.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout()) ?: Insets.NONE)
