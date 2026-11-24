package dev.syncr.prototype.notes

import dev.syncr.core.Brush
import dev.syncr.core.BrushFamily
import dev.syncr.core.BrushSize
import dev.syncr.core.InkColour
import dev.syncr.core.PenLook
import dev.syncr.core.TextStyle

/** One change from the Style panel (flow-v1 S.3). Each touches only its own attribute of each mark. */
sealed interface StyleChange {
    /** A named ink or an exact OKLCH one. Text takes the five named inks only. */
    data class Ink(val ink: dev.syncr.prototype.notes.Ink) : StyleChange
    /** Scales every stroke's size by [factor] (0.25 to 4, 1 unchanged), to the nearest of the three brush sizes. */
    data class Scale(val factor: Float) : StyleChange
    /** One step thicker or thinner: the brush sizes are three (2, 4 and 8 units), so x1.25 and x0.8 are one step each way. */
    data object Thicker : StyleChange
    data object Thinner : StyleChange
    data class Pen(val tool: InkTool) : StyleChange
}

/** The restyle rules, pure. A rule that changes nothing returns its input, so nothing is staged for it. */
object StyleRules {
    fun brush(b: Brush, change: StyleChange): Brush = when (change) {
        is StyleChange.Ink -> when (val ink = change.ink) {
            is Ink.Named -> b.copy(colour = ink.colour, customInk = null)
            is Ink.Custom -> b.copy(colour = InkColour.INK, customInk = ink.oklch)
        }
        is StyleChange.Scale -> b.copy(size = Thickness.sizeFor(b.size, change.factor))
        StyleChange.Thicker -> b.copy(size = step(b.size, +1))
        StyleChange.Thinner -> b.copy(size = step(b.size, -1))
        is StyleChange.Pen -> when (change.tool) {
            InkTool.HIGHLIGHTER -> b.copy(family = BrushFamily.HIGHLIGHTER, look = null)
            else -> b.copy(family = BrushFamily.PEN, look = change.tool.look?.takeIf { it != PenLook.FOUNTAIN })
        }
    }

    /** Text takes colour only. */
    fun text(s: TextStyle, change: StyleChange): TextStyle = when {
        change is StyleChange.Ink && change.ink is Ink.Named -> s.copy(colour = change.ink.colour)
        else -> s
    }

    private fun step(size: BrushSize, by: Int): BrushSize {
        val all = BrushSize.entries
        return all[(size.ordinal + by).coerceIn(0, all.size - 1)]
    }
}

/**
 * The Style panel's thickness slider (flow-v1 R1.7): its position 0..1 is a factor from 0.25 to 4 in even steps by ratio, 1 in the
 * middle. A brush has three sizes (2, 4 and 8 units), so the stored result is the size nearest the scaled width, by ratio.
 */
object Thickness {
    const val MIN = 0.25f
    const val MAX = 4f

    /** The factor at slider position [t] (0 left, 1 right). */
    fun factor(t: Float): Float = MIN * Math.pow((MAX / MIN).toDouble(), t.coerceIn(0f, 1f).toDouble()).toFloat()

    /** The slider position of [factor]. */
    fun position(factor: Float): Float =
        (Math.log((factor.coerceIn(MIN, MAX) / MIN).toDouble()) / Math.log((MAX / MIN).toDouble())).toFloat()

    private val WIDTHS by lazy { floatArrayOf(inkNumbers.widthSmall, inkNumbers.widthMedium, inkNumbers.widthLarge) }

    /** The brush size whose width is nearest [size]'s width times [factor] (nearest by ratio). */
    fun sizeFor(size: BrushSize, factor: Float): BrushSize {
        val target = WIDTHS[size.ordinal] * factor.coerceIn(MIN, MAX)
        return BrushSize.entries.minBy { Math.abs(Math.log((WIDTHS[it.ordinal] / target).toDouble())) }
    }
}
