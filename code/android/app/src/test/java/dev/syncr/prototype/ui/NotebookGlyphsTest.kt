package dev.syncr.prototype.ui

import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Test

class NotebookGlyphsTest {
    @Test fun twelveDistinctGlyphsAndTheFolderComesFirst() {
        val names = NotebookGlyphs.all.map { it.first }
        assertEquals(12, names.size); assertEquals(names.size, names.toSet().size)
        assertEquals("folder", names.first())
        NotebookGlyphs.all.forEach { (name, art) -> assertEquals(name, art.name) }
    }

    @Test fun aNameTheCoreDoesNotKnowShowsTheFolder() {
        assertSame(PenArtData.FOLDER, NotebookGlyphs.of(""))
        assertSame(PenArtData.FOLDER, NotebookGlyphs.of("sparkles"))
        assertSame(PenArtData.BOLT, NotebookGlyphs.of("bolt"))
    }
}
