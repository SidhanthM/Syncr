package dev.syncr.prototype.stipple

import dev.syncr.prototype.ui.theme.Motion

/**
 * Where a soft front starts and travels (see [SoftFront]). [Down] is from the top edge (default); [From] spreads from a
 * touched point; [Writing] travels along (1, 0.35), for arrivals with no touch.
 */
sealed interface Front {
    data object Down : Front
    data object Writing : Front
    /** A point given as a fraction of the bounds (0..1 each way). */
    data class From(val x: Float, val y: Float) : Front
}

/**
 * Ordered-dither stipple, the Mac's `Dither.swift` pattern (4x4 Bayer, cells about 3 dp). Reveals use [SoftFront] instead;
 * this draws the loading paper and a canvas card's grain edge. [frame] steps the companion covers.
 */
internal object Stipple {
    private val bayer = intArrayOf(0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5)

    /** The pattern's threshold at a cell, in 0..1 (the Mac's `Dither.threshold`). */
    fun threshold(x: Int, y: Int): Double = (bayer[(y and 3) * 4 + (x and 3)] + 0.5) / 16

    /** The step ([0, STIPPLE_FRAMES]) of a dissolve at [progress]; a leaving dissolve plays the same frames backwards. */
    fun frame(progress: Float, leaving: Boolean = false): Int {
        val p = (if (leaving) 1f - progress else progress).coerceIn(0f, 1f)
        return Math.round(p * Motion.STIPPLE_FRAMES)
    }

    fun columns(width: Float, cell: Float) = maxOf(4, minOf(512, Math.ceil((width / cell).toDouble()).toInt()))
    fun rows(height: Float, cell: Float) = maxOf(4, minOf(512, Math.ceil((height / cell).toDouble()).toInt()))

    /** Cell size in canvas units that is [dp] dp on screen at [pixelsPerUnit] pixels per unit (the page is in canvas units). */
    fun cellUnits(pixelsPerUnit: Float, density: Float, dp: Float = Motion.STIPPLE_CELL_DP): Float =
        (dp * density / maxOf(0.01f, pixelsPerUnit)).coerceIn(1f, 64f)

    /**
     * The edge of something with no edge: whether the cell shows when the outer [edge] share of the shorter side breaks into
     * grain, thinning to nothing at the border.
     */
    fun edgeShown(x: Int, y: Int, columns: Int, rows: Int, edge: Double = 0.14): Boolean {
        val width = maxOf(1.0, edge * minOf(columns, rows))
        val d = minOf(minOf(x, columns - 1 - x), minOf(y, rows - 1 - y)) + 0.5
        return d >= width || threshold(x, y) < d / width
    }
}
