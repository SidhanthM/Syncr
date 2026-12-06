package dev.syncr.prototype.notes

import dev.syncr.core.EntityHead
import dev.syncr.core.EventCursor
import dev.syncr.core.NoteKind
import dev.syncr.core.NoteSnapshot
import dev.syncr.core.PagePattern
import dev.syncr.core.PageView
import dev.syncr.core.ResolvedPageStyle
import dev.syncr.core.Rgba
import dev.syncr.core.SheetView
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class OpenPageTest {
    private val style = ResolvedPageStyle(PagePattern.NONE, null, Rgba(150u, 150u, 150u, 128u), 82.6f)
    private fun page(id: String, auto: Boolean, dead: Boolean = false) =
        PageView(id, 1600f, 2262.9f, auto, dead, EntityHead("h-$id", null), null, EntityHead("s-$id", null), style)
    private fun note(pages: List<PageView>, kind: NoteKind = NoteKind.NOTE) = NoteSnapshot(
        "note", "T", null, EntityHead("c", null), listOf(SheetView("a", "c-a")), emptyList(), 1u,
        EventCursor("s", 1u), null, null, emptyList(), emptyList(), pages = pages, kind = kind)

    @Test fun oneAutoHeightPageOrNoPageListIsAnOpenPage() {
        assertFalse(OpenPage.hasFixedPages(note(emptyList())))
        assertFalse(OpenPage.hasFixedPages(note(listOf(page("a", auto = true)))))
        // Deleted pages do not count.
        assertFalse(OpenPage.hasFixedPages(note(listOf(page("a", auto = true), page("b", auto = false, dead = true)))))
    }

    @Test fun aFixedSizeOrASecondPageIsFixedPages() {
        assertTrue(OpenPage.hasFixedPages(note(listOf(page("a", auto = false)))))
        assertTrue(OpenPage.hasFixedPages(note(listOf(page("a", auto = true), page("b", auto = true)))))
    }

    @Test fun aCanvasHasNoPagesToFix() {
        assertFalse(OpenPage.hasFixedPages(note(listOf(page("a", auto = false)), NoteKind.CANVAS)))
    }
}
