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
import dev.syncr.core.TextBlockView
import dev.syncr.core.TextRole
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NoteLayoutTest {
    private fun style(paper: Rgba) = ResolvedPageStyle(PagePattern.NONE, paper, Rgba(150u, 150u, 150u, 128u), 82.6f)
    private fun page(id: String, paper: Rgba = Rgba(255u, 255u, 255u, 255u)) =
        PageView(id, 1600f, 2262.9f, false, false, EntityHead("h-$id", null), null, EntityHead("s-$id", null), style(paper))
    private fun note(pages: List<PageView>, sheets: List<String> = pages.map { it.sheetId }, blocks: List<TextBlockView> = emptyList()) = NoteSnapshot(
        "note", "T", null, EntityHead("c", null), EntityHead("c", null), sheets.map { SheetView(it, "c-$it", 0f, 0f) }, emptyList(), 1u,
        EventCursor("s", 1u), null, null, emptyList(), emptyList(), textBlocks = blocks, pages = pages, kind = NoteKind.NOTE)
    private fun spot(p: PageView, i: Int, x: Float, y: Float) = PageSpot(p.sheetId, i, i, x, y, p.width, p.height, false, p)

    @Test fun aLegacyColumnAndNoSnapshotPlaceNothingAndPutTheTextAtTheOrigin() {
        val none = NoteLayout.of(null, emptyList())
        assertTrue(none.placement.isEmpty()); assertEquals(0f to 0f, none.textOffset); assertNull(none.paper); assertTrue(none.textOffsets.isEmpty())
        val legacy = NoteLayout.of(note(listOf(page("a"))), emptyList())
        assertTrue(legacy.placement.isEmpty()); assertEquals(0f to 0f, legacy.textOffset); assertNull(legacy.paper)
    }

    @Test fun theTextSitsOnItsOwnSheetsPlaceAndEveryOtherSheetIsRelativeToIt() {
        val a = page("a"); val b = page("b", paper = Rgba(10u, 10u, 10u, 255u))
        val spots = listOf(spot(a, 0, 7f, 9f), spot(b, 1, 0f, 3120f))
        val layout = NoteLayout.of(note(listOf(a, b), sheets = listOf("a", "old", "b")), spots)
        assertEquals(mapOf("a" to (7f to 9f), "old" to (7f to 9f), "b" to (0f to 3120f)), layout.placement)
        assertEquals(7f to 9f, layout.textOffset)                     // no document block: page 1's
        assertEquals(mapOf("a" to (0f to 0f), "old" to (0f to 0f), "b" to (-7f to 3111f)), layout.textOffsets)
        assertEquals(Rgba(255u, 255u, 255u, 255u).let { (it.a.toInt() shl 24) or (it.r.toInt() shl 16) or (it.g.toInt() shl 8) or it.b.toInt() }, layout.paper)
    }

    @Test fun aCustomPaperColourDecidesLightOrDarkInkElseTheThemeDoes() {
        val dark = page("a", Rgba(10u, 10u, 10u, 255u)); val light = page("a", Rgba(250u, 250u, 250u, 255u))
        assertTrue(NoteLayout.contentDark(listOf(spot(dark, 0, 0f, 0f)), night = false))
        assertFalse(NoteLayout.contentDark(listOf(spot(light, 0, 0f, 0f)), night = true))
        assertTrue(NoteLayout.contentDark(emptyList(), night = true)); assertFalse(NoteLayout.contentDark(emptyList(), night = false))
    }
}
