package dev.syncr.prototype.notes

import kotlin.math.max
import kotlin.math.min

/** A rectangle in canvas units. An edge may be infinite (the legacy page has no bottom). */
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

/** The fixed numbers of a note written before pages: one column 4,800 wide, the phone column 1,600 of it. */
object LegacyPage {
    val WIDTH get() = pageRules.legacyWidth
    val VIEW_HEIGHT get() = pageRules.legacyViewHeight
    val PHONE_COLUMN get() = pageRules.legacyPhoneColumn
}

/**
 * Where the paper is, in canvas units, and the rules the viewport, the wet ink and the cards take from it.
 * A note's pages, the legacy single column and the unbounded canvas each answer the same questions, so no
 * caller needs to know the paper's shape. Pure (no Android types).
 */
interface NoteGeometry {
    /** The scale at which the phone column fills the short side of the view. */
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
 * Paper in pages. With no [spots] it is today's note: one column with no bottom and no sides, 4,800 wide to fit by, panned
 * down to the lowest ink plus one screen and sideways one screen past either edge of the column or of the ink beyond it
 * ([inkLeft], [inkRight]), so its margins are written in like the rest; nothing is above its top. With [inkInMargins] off new
 * ink is held to the column and the view reaches only the column and the ink already beyond it, which is still drawn. With [spots] it is
 * the note's live pages as `layout_pages` placed them: the visible bounds stay on the pages plus a margin, and a document
 * smaller than the view is centred.
 */
data class PagedGeometry(val lowestInk: Float = 0f, val spots: List<PageSpot> = emptyList(), val focusRow: Int? = null,
    val inkLeft: Float = 0f, val inkRight: Float = 0f, val inkInMargins: Boolean = true) : NoteGeometry {
    private val legacy get() = spots.isEmpty()
    /** What the view may pan over: every page, or in paginated mode only the row being read. */
    private val region = focusRow?.let { r -> spots.filter { it.row == r } }?.takeIf { it.isNotEmpty() } ?: spots
    private val left = region.minOfOrNull { it.x } ?: 0f
    private val top = region.minOfOrNull { it.y } ?: 0f
    private val right = region.maxOfOrNull { it.right } ?: LegacyPage.WIDTH
    private val bottom = region.maxOfOrNull { it.bottom } ?: 0f

    /** What fit-width fits: the widest row, but a legacy auto-height page counts as its 1,600 phone column. */
    private fun fitWidth(): Float {
        val rows = PageSpots.rows(spots)
        return rows.maxOf { row ->
            row.maxOf { if (it.autoHeight) it.x + minOf(it.width, LegacyPage.PHONE_COLUMN) else it.right } - row.minOf { it.x }
        }
    }

    override fun fitScale(viewWidth: Int, viewHeight: Int) =
        if (legacy) (min(viewWidth, viewHeight).toFloat() / LegacyPage.PHONE_COLUMN).coerceAtLeast(0.001f)
        else (viewWidth / (fitWidth() + 2 * Xn.SIDE_MARGIN)).coerceAtLeast(0.001f)

    override fun scaleRange(fit: Float) =
        if (legacy) (fit * 0.5f)..max(fit * 6f, 3f) else Xn.scaleOf(Xn.MIN_ZOOM)..Xn.scaleOf(Xn.MAX_ZOOM)

    /** min and max offsets for [scale]: x then y. A document smaller than the view has one offset (centred). */
    private fun limits(scale: Float, viewWidth: Int, viewHeight: Int): FloatArray {
        val minX: Float; val maxX: Float; val minY: Float; val maxY: Float
        val width = (right - left + 2 * Xn.SIDE_MARGIN) * scale
        if (width <= viewWidth) { minX = (viewWidth - (right + left) * scale) / 2; maxX = minX }
        else { maxX = (Xn.SIDE_MARGIN - left) * scale; minX = viewWidth - (right + Xn.SIDE_MARGIN) * scale }
        val height = (bottom - top + 2 * Xn.VERTICAL_MARGIN) * scale
        if (height <= viewHeight) { minY = (viewHeight - (bottom + top) * scale) / 2; maxY = minY }
        else { maxY = (Xn.VERTICAL_MARGIN - top) * scale; minY = viewHeight - (bottom + Xn.VERTICAL_MARGIN) * scale }
        return floatArrayOf(minX, maxX, minY, maxY)
    }

    override fun clamp(m: SheetMapping, viewWidth: Int, viewHeight: Int): SheetMapping {
        if (legacy) {
            val minScale = viewWidth / LegacyPage.WIDTH
            val scale = max(m.scale, minScale)
            val across = sideways(scale, viewWidth)
            val minY = -max(0f, lowestInk) * scale
            return SheetMapping(scale, m.tx.coerceIn(across.start, across.endInclusive), m.ty.coerceIn(minY, 0f))
        }
        val range = scaleRange(0f)
        val scale = m.scale.coerceIn(range.start, range.endInclusive)
        val l = limits(scale, viewWidth, viewHeight)
        return SheetMapping(scale, m.tx.coerceIn(l[0], l[1]), m.ty.coerceIn(l[2], l[3]))
    }

    override fun flingBounds(m: SheetMapping, viewWidth: Int, viewHeight: Int): FlingBounds {
        if (legacy) {
            val across = sideways(m.scale, viewWidth)
            val minY = -lowestInk * m.scale
            return FlingBounds(m.tx.toInt(), m.ty.toInt(), across.start.toInt(), minY.toInt(), across.endInclusive.toInt())
        }
        val l = limits(m.scale, viewWidth, viewHeight)
        return FlingBounds(m.tx.toInt(), m.ty.toInt(), l[0].toInt(), l[2].toInt(), l[1].toInt(), l[3].toInt())
    }

    /** The `tx` a one-page column's view may have: one screen past either edge of the column or of the ink beyond it, or with ink in margins off only as far as those. */
    private fun sideways(scale: Float, viewWidth: Int): ClosedFloatingPointRange<Float> {
        val left = -min(0f, inkLeft) * scale
        val right = -max(LegacyPage.WIDTH, inkRight) * scale
        return if (inkInMargins) right..(viewWidth + left) else min(left, viewWidth + right)..left
    }

    override val newInkAcross get() = if (legacy && !inkInMargins) 0f..LegacyPage.WIDTH else null

    override fun contains(x: Float, y: Float) = if (legacy) y >= 0f else spots.any { it.contains(x, y) }

    override fun inkClip(x: Float, y: Float): CanvasRect? = if (legacy) newInkAcross?.let { column.copy(left = it.start, right = it.endInclusive) } ?: column
        else spots.firstOrNull { it.contains(x, y) }?.rect

    override val paper: List<CanvasRect> get() = if (legacy) listOf(column) else spots.map { it.rect }

    /** The page a canvas point is on; null on the desk, or always on a legacy column (which is not a page list). */
    fun pageAt(x: Float, y: Float): PageSpot? = spots.firstOrNull { it.contains(x, y) }

    override val thumbnailWidth get() = spots.firstOrNull()?.width ?: LegacyPage.WIDTH
    override val thumbnailHeight get() = LegacyPage.VIEW_HEIGHT

    private val column get() = CanvasRect(Float.NEGATIVE_INFINITY, 0f, Float.POSITIVE_INFINITY, Float.POSITIVE_INFINITY)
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
