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
import org.junit.Assert.*
import org.junit.Test

/** Page navigation, moved out of the note view, over the core's own page layout. */
class PageNavigationHostTest {
    private val style = ResolvedPageStyle(PagePattern.NONE, null, Rgba(150u, 150u, 150u, 128u), 82.6f)
    private fun page(id: String) = PageView(id, 1600f, 2262.9f, false, false, EntityHead("h-$id", null), null, EntityHead("s-$id", null), style)
    private fun note(ids: List<String>) = NoteSnapshot(
        "note", "T", null, EntityHead("c", null), EntityHead("c", null), ids.map { SheetView(it, "c-$it", 0f, 0f) }, emptyList(), 1u,
        EventCursor("s", 1u), null, null, emptyList(), emptyList(), pages = ids.map(::page), kind = NoteKind.NOTE)

    private val flip = PageViewSettings(flip = true)
    private val w = 1080; private val h = 2200

    @Test fun laysOutOnlyWhenThePagesOrSettingsChangeAndKeepsTheFocusOnARow() {
        var calls = 0
        val nav = PageNavigation { s, v -> calls++; PageSpots.of(s, v) }
        val three = note(listOf("a", "b", "c"))
        nav.layout(three, flip); nav.layout(three, flip)
        assertEquals(1, calls); assertEquals(listOf("a", "b", "c"), nav.spots.map { it.sheetId })
        nav.layout(three, PageViewSettings()); assertEquals(2, calls)
        nav.layout(three, flip)
        nav.goTo("c", 1f, flip = true, w, h)
        assertEquals(2, nav.focusRow); assertTrue(nav.onLastRow())
        nav.layout(note(listOf("a")), flip) // a page went: the focus comes back onto the rows there are
        assertEquals(0, nav.focusRow)
        nav.layout(null, flip)
        assertTrue(nav.spots.isEmpty()); assertNull(nav.currentPage(SheetMapping(1f, 0f, 0f), w, h))
    }

    @Test fun goingToAPageShowsItsTopAndFocusesItsRowOnlyWhenPaginated() {
        val nav = PageNavigation()
        nav.layout(note(listOf("a", "b", "c")), PageViewSettings())
        val b = nav.spot("b")!!
        assertEquals(PageNav.showing(b, .5f, w, h), nav.goTo("b", .5f, flip = false, w, h))
        assertEquals(0, nav.focusRow)
        assertNull(nav.goTo("zz", .5f, flip = false, w, h))
        assertEquals(b, nav.pageAt(b.x + 1f, b.y + 1f)); assertNull(nav.pageAt(-1e6f, -1e6f))
        assertNull(nav.closedRow(flip = false))
        nav.layout(note(listOf("a", "b", "c")), flip)
        nav.goTo("b", .5f, flip = true, w, h)
        assertEquals(1, nav.focusRow); assertEquals(1, nav.closedRow(flip = true)); assertFalse(nav.onLastRow())
    }

    @Test fun aPageAskedForBeforeItExistsIsHandedOutOnceItArrivesAndTheViewHasASize() {
        val nav = PageNavigation()
        nav.layout(note(listOf("a")), PageViewSettings())
        assertNull(nav.takeArrived(hasSize = true))
        nav.goToWhenAdded("b")
        assertNull(nav.takeArrived(hasSize = true))
        nav.layout(note(listOf("a", "b")), PageViewSettings())
        assertNull(nav.takeArrived(hasSize = false))
        assertEquals("b", nav.takeArrived(hasSize = true))
        assertNull(nav.takeArrived(hasSize = true))
    }

    @Test fun flippingMovesOneRowGlidesWithTheStripOpenAndStopsAtEitherEnd() {
        val nav = PageNavigation()
        nav.layout(note(listOf("a", "b", "c")), flip)
        assertNull(nav.flip(-1, 1f, w, h)); assertFalse(nav.gliding)
        val rows = PageSpots.rows(nav.spots)
        assertEquals(PageNav.showing(rows[1].first(), 1f, w, h), nav.flip(+1, 1f, w, h))
        assertTrue(nav.gliding); assertNull(nav.closedRow(flip = true))
        assertTrue(nav.glideEnded()); assertFalse(nav.glideEnded())
        assertEquals(1, nav.closedRow(flip = true))
        nav.flip(+5, 1f, w, h)
        assertEquals(2, nav.focusRow); assertTrue(nav.onLastRow())
        nav.glideEnded()
        assertNull(nav.flip(+1, 1f, w, h)); assertFalse(nav.gliding)
    }

    @Test fun thePageInViewIsReportedOnlyWhenItChanges() {
        val nav = PageNavigation()
        nav.layout(note(listOf("a", "b")), PageViewSettings())
        val onA = nav.goTo("a", .5f, false, w, h)!!
        assertEquals(Triple(0, 2, "a"), nav.pageChange(onA, w, h))
        assertNull(nav.pageChange(onA, w, h))
        val onB = nav.goTo("b", .5f, false, w, h)!!
        assertEquals(Triple(1, 2, "b"), nav.pageChange(onB, w, h))
        nav.layout(null, PageViewSettings())
        assertEquals(Triple(-1, 0, null), nav.pageChange(onB, w, h))
    }
}
