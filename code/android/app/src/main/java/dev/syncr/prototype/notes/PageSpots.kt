package dev.syncr.prototype.notes

import dev.syncr.core.NoteKind
import dev.syncr.core.NoteSnapshot
import dev.syncr.core.PageMode
import dev.syncr.core.PageRect
import dev.syncr.core.PageView
import dev.syncr.core.NotePageExtent
import dev.syncr.core.PageRules
import dev.syncr.core.layoutNotePages

/** The core's page numbers, read once (like `wireLimits()`): margins, gaps, zoom limits and the pull rules. */
internal val pageRules: PageRules by lazy { dev.syncr.core.pageRules() }

/** xnotes px (150 dpi) to note units, and back: 1600 units are 1240.157 px, so A4 portrait is exactly 1600 wide. All values come from the core. */
object Xn {
    val UNITS get() = pageRules.unitsPerXnotesPx
    /** Between pages. */
    val GAP get() = pageRules.pageGap
    /** Above the first row and below the last in scroll mode. */
    val VERTICAL_MARGIN get() = pageRules.verticalMargin
    val SIDE_MARGIN get() = pageRules.sideMargin
    /** Zoom percentages are xnotes percentages: 100% is one xnotes px per device px. */
    fun scaleOf(zoom: Float) = zoom / UNITS
    fun zoomOf(scale: Float) = scale * UNITS
    val MIN_ZOOM get() = pageRules.minZoom
    val MAX_ZOOM get() = pageRules.maxZoom
    val ZOOM_STEP get() = pageRules.zoomStep
    val FIT_SNAP get() = pageRules.fitSnap
}

/** Single, Double (pairs 1-2, 3-4) or Cover (1 alone, then 2-3, 4-5). A per-note view setting stored on this device. */
enum class PageArrangement { SINGLE, DOUBLE, COVER }

/** How a note's pages are laid out for reading on this device: [mode] and vertical scroll versus paginated [flip]. */
data class PageViewSettings(val mode: PageArrangement = PageArrangement.SINGLE, val flip: Boolean = false)

internal fun PageArrangement.core() = when (this) {
    PageArrangement.SINGLE -> PageMode.SINGLE
    PageArrangement.DOUBLE -> PageMode.DOUBLE
    PageArrangement.COVER -> PageMode.COVER
}

/** One live page at its place in canvas units. [row] is its row (a flip strip column in paginated mode). */
data class PageSpot(val sheetId: String, val index: Int, val row: Int, val x: Float, val y: Float, val width: Float, val height: Float,
    val autoHeight: Boolean, val resolved: PageView) {
    val right get() = x + width
    val bottom get() = y + height
    val rect get() = CanvasRect(x, y, right, bottom)
    fun contains(px: Float, py: Float) = px in x..right && py in y..bottom
}

/**
 * The note's live pages placed by the core's `layout_pages`. A legacy single-page note (one auto-height page, or no page list)
 * gives an empty list: it keeps today's open-ended column. Pure but for the core call, which tests replace via [layout].
 */
object PageSpots {
    fun isLegacy(snapshot: NoteSnapshot): Boolean {
        if (snapshot.kind == NoteKind.CANVAS) return false
        val live = snapshot.pages.filter { !it.tombstone }
        return live.isEmpty() || (live.size == 1 && live[0].autoHeight)
    }

    fun of(snapshot: NoteSnapshot, settings: PageViewSettings,
        layout: (List<NotePageExtent>, PageMode, Boolean) -> List<PageRect> = { pages, mode, flip -> layoutNotePages(pages, mode, flip) }): List<PageSpot> {
        if (snapshot.kind == NoteKind.CANVAS || isLegacy(snapshot)) return emptyList()
        val live = snapshot.pages.filter { !it.tombstone }
        val byId = live.associateBy { it.sheetId }
        val rects = layout(live.map { NotePageExtent(it.sheetId, it.width, it.height, it.autoHeight) }, settings.mode.core(), settings.flip)
        return rects.mapIndexed { i, r ->
            val page = byId.getValue(r.sheetId)
            PageSpot(r.sheetId, i, r.row.toInt(), r.x, r.y, page.width, page.height, page.autoHeight, page)
        }
    }

    /** The row index of each page, for flipping a whole row at once. */
    fun rows(spots: List<PageSpot>): List<List<PageSpot>> = spots.groupBy { it.row }.toSortedMap().values.toList()
}
