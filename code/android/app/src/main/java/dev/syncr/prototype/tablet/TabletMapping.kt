package dev.syncr.prototype.tablet

import dev.syncr.prototype.link.CanvasRect
import kotlin.math.min

/** An axis-aligned rectangle in pad pixels. */
data class PadRect(val left: Double, val top: Double, val width: Double, val height: Double) {
    val right get() = left + width
    val bottom get() = top + height
}

/**
 * Tablet mode: where the pad's active area sits. One scale for both axes, letterboxed in the part of the pad
 * [bounds] that is free, in the shape [aspectW] : [aspectH] (the Mac's view, or the pen frame). [startAligned]: the area hugs the
 * left of [bounds] (spare width goes to the right) instead of being centred. Pure Kotlin.
 */
class TabletMapper(val bounds: PadRect, aspectW: Double, aspectH: Double, startAligned: Boolean = false) {
    init { require(aspectW > 0 && aspectH > 0 && aspectW.isFinite() && aspectH.isFinite()) }

    val activeArea: PadRect = letterbox(bounds, aspectW, aspectH, startAligned)

    companion object {
        /** The largest rectangle of shape aspectW:aspectH in [bounds]: centred, or against its left edge when [startAligned]. */
        fun letterbox(bounds: PadRect, aspectW: Double, aspectH: Double, startAligned: Boolean = false): PadRect {
            val scale = min(bounds.width / aspectW, bounds.height / aspectH)
            val w = aspectW * scale
            val h = aspectH * scale
            val left = if (startAligned) bounds.left else bounds.left + (bounds.width - w) / 2
            return PadRect(left, bounds.top + (bounds.height - h) / 2, w, h)
        }
    }
}

/**
 * The mapper for the rectangle of the note's canvas the pad stands for: its own shape, one scale. [local] (the pen frame, which has
 * the pad's shape) fills the pad from the left; Whole view (the Mac's window) is centred, so the note is never squashed. With no
 * [rect] yet the area is the pad, and the pen writes nothing.
 */
fun padMapper(bounds: PadRect, rect: CanvasRect?, local: Boolean) =
    if (rect != null) TabletMapper(bounds, rect.w, rect.h, startAligned = local) else TabletMapper(bounds, bounds.width, bounds.height)

/** Whether a mapper made for [built] (width over height; null: none) would stretch [rect] and has to be made again. */
fun needsRemap(built: Double?, rect: CanvasRect?): Boolean {
    val now = rect?.let { it.w / it.h }
    return if (built == null || now == null) built != now else kotlin.math.abs(built - now) > 0.001
}
