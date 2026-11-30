package dev.syncr.prototype.notes

import dev.syncr.core.NoteKind
import dev.syncr.core.NoteSnapshot
import dev.syncr.core.PageView

/**
 * A note's pages as laid out for this device's reading settings, and where the reader is among them: the row in focus when
 * paginated, the glide between rows, a page asked for before it exists, and the page last reported. Pure; the note view owns
 * the viewport, the scroller and when to redraw, and asks this where to go.
 */
internal class PageNavigation(
    private val place: (NoteSnapshot, PageViewSettings) -> List<PageSpot> = { snapshot, settings -> PageSpots.of(snapshot, settings) },
) {
    /** The live pages in canvas units; empty for a legacy column or a canvas. */
    var spots: List<PageSpot> = emptyList()
        private set
    private var layoutKey: Triple<NoteKind, List<PageView>, PageViewSettings>? = null

    /** Paginated: the row in view. The strip outside it is closed off, except while [gliding]. */
    var focusRow = 0
        private set

    /** Paginated: gliding to another row, with the whole strip open. */
    var gliding = false
        private set
    private var goToSheet: String? = null
    private var reported = Triple(-2, -2, null as String?)

    /** Lays the pages out (the core's layout) when the pages, the kind or the settings changed; every edit brings a new snapshot. */
    fun layout(snapshot: NoteSnapshot?, settings: PageViewSettings) {
        val key = snapshot?.let { Triple(it.kind, it.pages, settings) }
        if (key != layoutKey) {
            spots = if (snapshot == null) emptyList() else place(snapshot, settings)
            layoutKey = key
        }
        focusRow = focusRow.coerceIn(0, maxOf(0, PageSpots.rows(spots).size - 1))
    }

    /** The focused row as the geometry closes the strip to it: paginated and not gliding, else null. */
    fun closedRow(flip: Boolean): Int? = if (flip && !gliding) focusRow else null

    /** Paginated: the focused row is the last. */
    fun onLastRow(): Boolean = focusRow >= PageSpots.rows(spots).size - 1

    fun spot(sheetId: String): PageSpot? = spots.firstOrNull { it.sheetId == sheetId }

    /** The page under a canvas point, or null. */
    fun pageAt(cx: Float, cy: Float): PageSpot? = spots.firstOrNull { it.contains(cx, cy) }

    /** The page in view, or null on a legacy column or a canvas. */
    fun currentPage(m: SheetMapping, width: Int, height: Int): PageSpot? = PageNav.currentPage(spots, m, width, height)

    /** Where page [sheetId] shows from its top at [scale], or null when there is no such page. Paginated, its row takes the focus. */
    fun goTo(sheetId: String, scale: Float, flip: Boolean, width: Int, height: Int): SheetMapping? {
        val spot = spot(sheetId) ?: return null
        if (flip) focusRow = spot.row
        return PageNav.showing(spot, scale, width, height)
    }

    /** Page [sheetId] is shown once a later layout has it. */
    fun goToWhenAdded(sheetId: String) {
        goToSheet = sheetId
    }

    /** The page asked for by [goToWhenAdded], once the layout has it and the view has a size; handed out once. */
    fun takeArrived(hasSize: Boolean): String? {
        val id = goToSheet ?: return null
        if (spots.none { it.sheetId == id } || !hasSize) return null
        goToSheet = null
        return id
    }

    /**
     * Paginated: moves the focus [delta] rows and starts the glide; where the new row's first page shows at [scale]. Null when the
     * focus is already at that end (nothing changes).
     */
    fun flip(delta: Int, scale: Float, width: Int, height: Int): SheetMapping? {
        val rows = PageSpots.rows(spots)
        val target = (focusRow + delta).coerceIn(0, rows.size - 1)
        if (target == focusRow) return null
        focusRow = target
        gliding = true
        return PageNav.showing(rows[target].first(), scale, width, height)
    }

    /** The glide's scroll has ended: true when there was a glide (the strip closes to the row again). */
    fun glideEnded(): Boolean {
        if (!gliding) return false
        gliding = false
        return true
    }

    /** The page in view as (index, count, sheet), when that changed since it was last handed out; else null. */
    fun pageChange(m: SheetMapping, width: Int, height: Int): Triple<Int, Int, String?>? {
        val page = currentPage(m, width, height)
        val now = Triple(page?.index ?: -1, spots.size, page?.sheetId)
        if (now == reported) return null
        reported = now
        return now
    }
}
