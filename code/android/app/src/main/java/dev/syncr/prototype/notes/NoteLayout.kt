package dev.syncr.prototype.notes

import android.content.Context
import dev.syncr.core.NoteSnapshot

/**
 * Where a note's sheets and its text sit once its pages are placed, shared by the notes screen ([NoteCanvasView.layoutPages]) and the
 * pad. [placement] is each sheet's place on the paper (empty for a legacy column and a canvas), [textOffset] the text's origin (its
 * sheet's place), [textOffsets] every sheet's place relative to the text's, and [paper] the colour of the page the text sits on.
 * Pure but for the core calls inside [PageNav] and [PageSpots].
 */
internal class NoteLayout(
    val placement: Map<String, Placement>,
    val textOffset: Placement,
    val textOffsets: Map<String, Placement>,
    val paper: Int?,
) {
    companion object {
        /** Places [snapshot] on its [spots] (from [PageSpots.of]); a null snapshot has nothing to place. */
        fun of(snapshot: NoteSnapshot?, spots: List<PageSpot>): NoteLayout {
            val placement = if (snapshot == null) emptyMap() else PageNav.placements(snapshot, spots)
            val sheet = snapshot?.let { PageNav.textSheet(it, spots) }
            val textOffset = sheet?.let(placement::get) ?: (0f to 0f)
            val paper = sheet?.let { id -> spots.firstOrNull { it.sheetId == id } }?.resolved?.resolvedStyle?.paper?.argb()
            val textOffsets = placement.mapValues { (_, v) -> (v.first - textOffset.first) to (v.second - textOffset.second) }
            return NoteLayout(placement, textOffset, textOffsets, paper)
        }

        /** Ink and text follow the paper: a custom paper colour decides light or dark ink, else the theme's [night] does. */
        fun contentDark(spots: List<PageSpot>, night: Boolean): Boolean {
            val paper = spots.firstOrNull()?.resolved?.resolvedStyle?.paper ?: return night
            return (0.299f * paper.r.toInt() + 0.587f * paper.g.toInt() + 0.114f * paper.b.toInt()) / 255f < 0.5f
        }

        /** The title band's words: the note's own title (or its date) and the notebook and when it was edited. */
        internal fun titleDisplay(context: Context, title: String, notebook: String?, editedMs: Long?): TitleDisplay {
            val now = System.currentTimeMillis()
            val h24 = android.text.format.DateFormat.is24HourFormat(context)
            val edited = editedMs?.let { "Edited " + dev.syncr.prototype.ui.friendlyTime(it, now, h24) }
            return TitleDisplay(dev.syncr.prototype.ui.displayTitle(title, now, h24), listOfNotNull(notebook ?: "Inbox", edited).joinToString(" · "))
        }
    }
}
