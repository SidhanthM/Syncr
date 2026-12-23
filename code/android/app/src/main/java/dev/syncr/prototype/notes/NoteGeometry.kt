package dev.syncr.prototype.notes

import kotlin.math.max
import kotlin.math.min

/** A rectangle in canvas units. An edge may be infinite (the open page has no bottom). */
data class CanvasRect(val left: Float, val top: Float, val right: Float, val bottom: Float) {
    fun contains(x: Float, y: Float) = x in left..right && y in top..bottom
}

/** A whole-pixel box in view pixels, y down; right and bottom are exclusive. */
data class PxRect(val left: Int, val top: Int, val right: Int, val bottom: Int)

/** The paper [paper] covers on screen under [frozen], clamped to the view; a null paper (no edges) is the whole view. */
fun canvasClip(frozen: SheetMapping, paper: CanvasRect?, width: Int, height: Int): PxRect {
    if (paper == null) return PxRect(0, 0, width, height)
    fun edge(units: Float, offset: Float, limit: Int) =
        if (units.isInfinite()) (if (units > 0) limit else 0) else Math.round(offset + units * frozen.scale).coerceIn(0, limit)
    return PxRect(edge(paper.left, frozen.tx, width), edge(paper.top, frozen.ty, height), edge(paper.right, frozen.tx, width), edge(paper.bottom, frozen.ty, height))
}

/** The fixed numbers of an open page: one column 4,800 wide, the phone column 1,600 of it. */
object LegacyPage {
    val WIDTH get() = pageRules.legacyWidth
    val VIEW_HEIGHT get() = pageRules.legacyViewHeight
    val PHONE_COLUMN get() = pageRules.legacyPhoneColumn
}

/**
 * Where the paper is, in canvas units, and the rules the viewport, the wet ink and the cards take from it. A note's open page
 * and the unbounded canvas each answer the same questions, so no caller needs to know the paper's shape. Pure (no Android types).
 */
interface NoteGeometry {
    /** The scale at which the phone column fills the short side of the view, or the whole text column its width when that is wider. */
    fun fitScale(viewWidth: Int, viewHeight: Int): Float

    /** The scales a pinch or a zoom button may reach. */
    fun scaleRange(fit: Float): ClosedFloatingPointRange<Float>

    /** Keeps the visible bounds on the paper (or does nothing, on an unbounded canvas). */
    fun clamp(m: SheetMapping, viewWidth: Int, viewHeight: Int): SheetMapping

    /** The scroll limits a fling may travel; a bounded paper has max offsets of 0. */
    fun flingBounds(m: SheetMapping, viewWidth: Int, viewHeight: Int): FlingBounds

    /** Whether a canvas point lies on the paper. */
    fun contains(x: Float, y: Float): Boolean

    /** The canvas x a new stroke is held to; null where it may go anywhere the paper does. */
    val newInkAcross: ClosedFloatingPointRange<Float>? get() = null

    /** The paper that wet ink starting at a canvas point is clipped to; null means no clip at all. */
    fun inkClip(x: Float, y: Float): CanvasRect?

    /** The sheets of paper to draw, in canvas units. Empty when the canvas has none. */
    val paper: List<CanvasRect>

    /** The extent library cards draw: width and the height of the view they show. */
    val thumbnailWidth: Float
    val thumbnailHeight: Float
}

/**
 * An open page: one column with no bottom, panned down to the lowest ink plus one screen; nothing is above its top. Sideways it is
 * as wide as the phone column ([LegacyPage.PHONE_COLUMN]), the text and the cards beside it ([textRight]) or the
 * ink beyond them ([inkLeft], [inkRight]), whichever reaches further, as Obsidian's note never scrolls sideways (quiet chrome
 * L15, the Mac's L14): at the fit the view does not move sideways, zoomed in it pans within that width, zoomed out (or a landscape
 * screen wider than it) it stays centred. With [inkInMargins] off new ink is held to the old 4,800 page.
 */
data class OpenPageGeometry(val lowestInk: Float = 0f, val inkLeft: Float = 0f, val inkRight: Float = 0f, val inkInMargins: Boolean = true,
    val textRight: Float = 0f, /** The text column with its margins. */ val textWidth: Float = 0f) : NoteGeometry {
    /** A column set wide on the Mac is shown whole, so that no line and no card's button is off the screen, unless its letters would be too small to read. */
    override fun fitScale(viewWidth: Int, viewHeight: Int): Float {
        val phone = (min(viewWidth, viewHeight) / LegacyPage.PHONE_COLUMN).coerceAtLeast(0.001f)
        val whole = viewWidth / textWidth
        return if (whole >= phone * SMALLEST_FIT) min(phone, whole) else phone // also with no size and no text yet, where `whole` is no number
    }

    override fun scaleRange(fit: Float) = Xn.scaleOf(pageRules.minZoom)..Xn.scaleOf(pageRules.maxZoom) // xnotes 12%..1600%, as the Mac

    override fun clamp(m: SheetMapping, viewWidth: Int, viewHeight: Int): SheetMapping {
        val minScale = viewWidth / LegacyPage.WIDTH
        val scale = max(m.scale, minScale)
        val across = sideways(scale, viewWidth)
        val minY = -max(0f, lowestInk) * scale
        return SheetMapping(scale, m.tx.coerceIn(across.start, across.endInclusive), m.ty.coerceIn(minY, 0f))
    }

    override fun flingBounds(m: SheetMapping, viewWidth: Int, viewHeight: Int): FlingBounds {
        val across = sideways(m.scale, viewWidth)
        val minY = -lowestInk * m.scale
        return FlingBounds(m.tx.toInt(), m.ty.toInt(), across.start.toInt(), minY.toInt(), across.endInclusive.toInt())
    }

    /** The `tx` the view may have: its edges inside the note's width, or that width centred when the view shows more than it. */
    private fun sideways(scale: Float, viewWidth: Int): ClosedFloatingPointRange<Float> {
        val left = min(0f, inkLeft)
        val right = maxOf(LegacyPage.PHONE_COLUMN, textRight, inkRight)
        val lo = viewWidth - right * scale
        val hi = -left * scale
        if (lo <= hi) return lo..hi
        val centred = (lo + hi) / 2
        return centred..centred
    }

    override val newInkAcross get() = if (!inkInMargins) 0f..LegacyPage.WIDTH else null

    override fun contains(x: Float, y: Float) = y >= 0f

    override fun inkClip(x: Float, y: Float): CanvasRect = newInkAcross?.let { column.copy(left = it.start, right = it.endInclusive) } ?: column

    override val paper: List<CanvasRect> get() = listOf(column)

    override val thumbnailWidth get() = LegacyPage.WIDTH
    override val thumbnailHeight get() = LegacyPage.VIEW_HEIGHT

    private val column get() = CanvasRect(Float.NEGATIVE_INFINITY, 0f, Float.POSITIVE_INFINITY, Float.POSITIVE_INFINITY)

    /** Of the phone column's scale. The Mac's column at its largest text size (2,930 units) is still shown whole; its letters are then about 7 dp high. */
    private companion object { const val SMALLEST_FIT = 0.54f }
}

/** No edges: pan anywhere, no paper to draw, ink clipped by nothing. The canvas editor fills in its own zoom range and fit. */
object CanvasGeometry : NoteGeometry {
    override fun fitScale(viewWidth: Int, viewHeight: Int) = 1f
    override fun scaleRange(fit: Float) = Xn.scaleOf(pageRules.canvasMinZoom)..Xn.scaleOf(pageRules.canvasMaxZoom) // xnotes 2%..6400%
    override fun clamp(m: SheetMapping, viewWidth: Int, viewHeight: Int) = m
    override fun flingBounds(m: SheetMapping, viewWidth: Int, viewHeight: Int) =
        FlingBounds(m.tx.toInt(), m.ty.toInt(), Int.MIN_VALUE / 2, Int.MIN_VALUE / 2, Int.MAX_VALUE / 2, Int.MAX_VALUE / 2)
    override fun contains(x: Float, y: Float) = true
    override fun inkClip(x: Float, y: Float): CanvasRect? = null
    override val paper: List<CanvasRect> get() = emptyList()
    override val thumbnailWidth get() = LegacyPage.WIDTH
    override val thumbnailHeight get() = LegacyPage.VIEW_HEIGHT
}
