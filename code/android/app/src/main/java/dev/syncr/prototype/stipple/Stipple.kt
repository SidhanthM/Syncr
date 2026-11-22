package dev.syncr.prototype.stipple

import dev.syncr.prototype.ui.theme.Motion

/**
 * The companion's ordered-dither stipple (editor-v2 §8), the same pattern as the Mac's `Dither.swift`: a 4 by 4 Bayer
 * matrix, cells of about 3 dp. Something new dissolves in through the pattern from its top edge down; leaving runs the
 * same frames backwards in [Motion.LEAVE_MS]; waiting is a denser band of cells drifting across placeholder lines.
 * Pure: the drawing code asks for masks and draws them.
 */
/**
 * Where a dissolve starts and which way it travels (flow-v1 A.1). [Down] is the companion's, from the top edge (the default, so
 * existing callers do not change); [From] spreads outward from a point the user touched; [Writing] travels along (1, 0.35),
 * left to right and slightly down, for things that arrive with no touch behind them.
 */
sealed interface Front {
    data object Down : Front
    data object Writing : Front
    /** A point given as a fraction of the bounds (0..1 each way); [key] rounds it to eighths so masks can be shared and cached. */
    data class From(val x: Float, val y: Float) : Front {
        val qx = Math.round(x.coerceIn(0f, 1f) * 8); val qy = Math.round(y.coerceIn(0f, 1f) * 8)
    }

    /** A small stable number for a mask cache key. */
    val key: Int get() = when (this) { Down -> 0; Writing -> 1; is From -> 2 + qy * 9 + qx }
}

internal object Stipple {
    private val bayer = intArrayOf(0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5)

    /** The pattern's threshold at a cell, in 0..1 (the Mac's `Dither.threshold`). */
    fun threshold(x: Int, y: Int): Double = (bayer[(y and 3) * 4 + (x and 3)] + 0.5) / 16

    /** How far the dissolve front has passed a cell: the pattern breaks up an edge that travels down. */
    fun arrival(x: Int, y: Int, rows: Int): Double = threshold(x, y) * 0.55 + y.toDouble() / maxOf(1, rows) * 0.45

    /** The front's position of a cell, 0 (first reached) to 1 (last): rows for [Front.Down], distance from the point for [Front.From], along (1, 0.35) for [Front.Writing]. */
    fun reach(x: Int, y: Int, columns: Int, rows: Int, front: Front): Double = when (front) {
        Front.Down -> y.toDouble() / maxOf(1, rows)
        Front.Writing -> (x + 0.35 * y) / maxOf(1.0, columns + 0.35 * rows)
        is Front.From -> {
            val ox = front.qx / 8.0 * columns; val oy = front.qy / 8.0 * rows
            val far = maxOf(Math.hypot(ox, oy), Math.hypot(columns - ox, oy), Math.hypot(ox, rows - oy), Math.hypot(columns - ox, rows - oy))
            Math.hypot(x + 0.5 - ox, y + 0.5 - oy) / maxOf(1.0, far)
        }
    }

    /** How far the front has passed a cell: the pattern breaks up an edge that travels from [front]'s origin. */
    fun arrival(x: Int, y: Int, columns: Int, rows: Int, front: Front): Double =
        threshold(x, y) * 0.55 + reach(x, y, columns, rows, front) * 0.45

    /** Whether the cell shows at [progress] (0 nothing, 1 everything) of an arriving dissolve. */
    fun shown(x: Int, y: Int, rows: Int, progress: Double): Boolean = progress >= 1.0 || arrival(x, y, rows) < progress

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

    /** Row-major flags of the cells shown at step [k] of [Motion.STIPPLE_FRAMES]. */
    fun mask(columns: Int, rows: Int, k: Int): BooleanArray {
        val passed = k.toDouble() / Motion.STIPPLE_FRAMES
        return BooleanArray(columns * rows) { i -> k >= Motion.STIPPLE_FRAMES || arrival(i % columns, i / columns, rows) < passed }
    }

    /**
     * Cells shown at step [k] for a front from anywhere. [density] under 1 keeps only that share of the pattern (a grain patch
     * for a press, which never covers more than [density] of its cells) and reaches full reach at the last step.
     */
    fun mask(columns: Int, rows: Int, k: Int, front: Front, density: Double = 1.0): BooleanArray {
        val passed = k.toDouble() / Motion.STIPPLE_FRAMES
        return BooleanArray(columns * rows) { i ->
            val x = i % columns; val y = i / columns
            threshold(x, y) < density && (k >= Motion.STIPPLE_FRAMES || arrival(x, y, columns, rows, front) < passed)
        }
    }

    /**
     * The edge of something with no edge (a canvas card, flow-v1 H.5): whether the cell shows when the outer [edge] share of the
     * shorter side breaks up into grain, thinning to nothing at the border and whole from the inner line on.
     */
    fun edgeShown(x: Int, y: Int, columns: Int, rows: Int, edge: Double = 0.14): Boolean {
        val width = maxOf(1.0, edge * minOf(columns, rows))
        val d = minOf(minOf(x, columns - 1 - x), minOf(y, rows - 1 - y)) + 0.5
        return d >= width || threshold(x, y) < d / width
    }

    /** Density of the waiting band at horizontal position [u] (0..1 across the loop): a soft bump the pattern turns into cells. */
    fun band(u: Double): Double {
        val d = Math.abs(((u % 1.0) + 1.0) % 1.0 - 0.5) * 2 // 0 at the middle of the band
        return (1.0 - d * 1.6).coerceIn(0.0, 1.0)
    }

    /** `SYNCR` debug builds only: a dissolve stops at this point and stays (screenshots). Null runs normally. */
    @Volatile var freeze: Float? = null
}
