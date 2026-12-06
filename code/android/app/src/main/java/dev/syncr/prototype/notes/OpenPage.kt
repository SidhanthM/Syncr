package dev.syncr.prototype.notes

import dev.syncr.core.NoteKind
import dev.syncr.core.NoteSnapshot
import dev.syncr.core.PageRules

/** The core's page numbers, read once (like `wireLimits()`): the legacy column's width and the zoom limits. */
internal val pageRules: PageRules by lazy { dev.syncr.core.pageRules() }

/** xnotes px (150 dpi) to note units, and back: 1600 units are 1240.157 px. All values come from the core. */
object Xn {
    val UNITS get() = pageRules.unitsPerXnotesPx
    /** Zoom percentages are xnotes percentages: 100% is one xnotes px per device px. */
    fun scaleOf(zoom: Float) = zoom / UNITS
    fun zoomOf(scale: Float) = scale * UNITS
    val ZOOM_STEP get() = pageRules.zoomStep
}

/** Every note is one open page: one auto-height sheet. A note with any other pages is a fixed-page note (decision 57), which the app no longer opens. */
object OpenPage {
    fun hasFixedPages(snapshot: NoteSnapshot): Boolean {
        if (snapshot.kind == NoteKind.CANVAS) return false
        val live = snapshot.pages.filter { !it.tombstone }
        return !(live.isEmpty() || (live.size == 1 && live[0].autoHeight))
    }
}
