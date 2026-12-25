package dev.syncr.prototype.tablet

import dev.syncr.prototype.link.CanvasRect
import kotlin.math.min

/** An axis-aligned rectangle in pad pixels. */
data class PadRect(val left: Double, val top: Double, val width: Double, val height: Double) {
    val right get() = left + width
    val bottom get() = top + height
}

/**
 * The pad's active area: one scale, letterboxed in [bounds] with shape [aspectW]:[aspectH] (Mac view or pen frame).
 * [startAligned] hugs the left instead of centring.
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
 * Mapper for the pad's rectangle of the canvas, one scale: [local] (pen frame, pad-shaped) fills from the left; Whole view is
 * centred. No [rect]: area is the pad, pen writes nothing.
 */
fun padMapper(bounds: PadRect, rect: CanvasRect?, local: Boolean) =
    if (rect != null) TabletMapper(bounds, rect.w, rect.h, startAligned = local) else TabletMapper(bounds, bounds.width, bounds.height)

/** Whether a mapper made for [built] (width over height; null: none) would stretch [rect] and has to be made again. */
fun needsRemap(built: Double?, rect: CanvasRect?): Boolean {
    val now = rect?.let { it.w / it.h }
    return if (built == null || now == null) built != now else kotlin.math.abs(built - now) > 0.001
}
