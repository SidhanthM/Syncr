package dev.syncr.prototype.notes

import dev.syncr.core.NotePageExtent
import dev.syncr.core.PageMode
import dev.syncr.core.PageRect
import dev.syncr.core.PullAxis
import dev.syncr.core.PullInput
import dev.syncr.core.flipDecision
import dev.syncr.core.layoutNotePages
import dev.syncr.core.layoutStrip
import dev.syncr.core.pageRules
import dev.syncr.core.pullThresholds
import java.io.File
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** The shared flip and strip vectors (`code/shared/layout/flip-v1.json`, `strip-v1.json`) through the generated Kotlin binding: the phone's flip tests live here, once. */
class PageRulesHostTest {
    private fun file(name: String) = JSONObject(File("../../shared/layout/$name").canonicalFile.readText())
    private fun f(j: JSONObject, key: String) = j.getDouble(key).toFloat()
    private fun input(kind: String) = if (kind == "scroll") PullInput.SCROLL else PullInput.TOUCH
    private fun thresholds(i: JSONObject) = pullThresholds(f(i, "view_width"), f(i, "zoom_percent"), input(i.getString("kind")), f(i, "density"))

    @Test fun sharedPullThresholdsMatch() {
        val all = file("flip-v1.json").getJSONArray("thresholds")
        assertTrue(all.length() >= 8)
        for (n in 0 until all.length()) {
            val v = all.getJSONObject(n); val name = v.getString("name"); val e = v.getJSONObject("expected")
            val got = thresholds(v.getJSONObject("input"))
            assertEquals("$name flip", f(e, "flip"), got.flip, 1e-3f)
            assertEquals("$name add", f(e, "add"), got.add, 1e-3f)
            assertEquals("$name flick", f(e, "flick_flip"), got.flickFlip, 1e-3f)
            assertEquals("$name flick speed", f(e, "flick_speed"), got.flickSpeed, 1e-3f)
            assertEquals("$name veto", f(e, "veto_speed"), got.vetoSpeed, 1e-3f)
            assertEquals("$name vertical", f(e, "vertical_add"), got.verticalAdd, 1e-3f)
            assertEquals("$name cap", f(e, "stretch_cap"), got.stretchCap, 1e-3f)
        }
    }

    @Test fun sharedFlipDecisionsMatch() {
        val all = file("flip-v1.json").getJSONArray("decisions")
        assertTrue(all.length() >= 25)
        for (n in 0 until all.length()) {
            val v = all.getJSONObject(n); val i = v.getJSONObject("input")
            val axis = if (i.getString("axis") == "vertical") PullAxis.VERTICAL else PullAxis.HORIZONTAL
            val got = flipDecision(thresholds(i), axis, f(i, "pull"), f(i, "velocity"), i.getLong("age_ms"), i.getBoolean("last"))
            assertEquals(v.getString("name"), v.getString("expected").uppercase(), got.name)
        }
    }

    private fun rects(a: JSONArray) = List(a.length()) { a.getJSONObject(it).let { r -> PageRect(r.getString("sheet_id"), r.getInt("row").toUInt(), f(r, "x"), f(r, "y"), f(r, "width"), f(r, "height")) } }
    private fun assertRects(name: String, want: List<PageRect>, got: List<PageRect>) {
        assertEquals(name, want.size, got.size)
        for (i in want.indices) {
            assertEquals(name, want[i].sheetId, got[i].sheetId); assertEquals("$name row", want[i].row, got[i].row)
            assertEquals("$name x", want[i].x, got[i].x, 1e-3f); assertEquals("$name y", want[i].y, got[i].y, 1e-3f)
            assertEquals("$name w", want[i].width, got[i].width, 1e-3f); assertEquals("$name h", want[i].height, got[i].height, 1e-3f)
        }
    }

    @Test fun sharedStripVectorsMatch() {
        val all = file("strip-v1.json").getJSONArray("strips")
        assertTrue(all.length() >= 6)
        for (n in 0 until all.length()) {
            val v = all.getJSONObject(n); val i = v.getJSONObject("input")
            assertRects(v.getString("name"), rects(v.getJSONArray("expected")), layoutStrip(rects(i.getJSONArray("rects")), f(i, "gap")))
        }
    }

    @Test fun sharedNoteLayoutVectorsMatch() {
        val all = file("strip-v1.json").getJSONArray("note_layouts")
        assertTrue(all.length() >= 5)
        for (n in 0 until all.length()) {
            val v = all.getJSONObject(n); val i = v.getJSONObject("input")
            val pages = i.getJSONArray("pages").let { a -> List(a.length()) { a.getJSONObject(it).let { p -> NotePageExtent(p.getString("sheet_id"), f(p, "width"), f(p, "height"), p.getBoolean("auto_height")) } } }
            val mode = when (i.getString("mode")) { "double" -> PageMode.DOUBLE; "cover" -> PageMode.COVER; else -> PageMode.SINGLE }
            assertRects(v.getString("name"), rects(v.getJSONArray("expected")), layoutNotePages(pages, mode, i.getBoolean("flip")))
        }
    }

    @Test fun thePageRulesAreTheNumbersThePhoneUsedToType() {
        val r = pageRules()
        assertEquals(listOf(400f, 20.6f, 62f), listOf(r.flipGap, r.sideMargin, r.verticalMargin))
        assertEquals(1600f / 1240.157f, r.unitsPerXnotesPx, 1e-6f)
        assertEquals(listOf(0.12f, 16f, 1.25f), listOf(r.minZoom, r.maxZoom, r.zoomStep))
        assertEquals(listOf(4800f, 3000f, 1600f), listOf(r.legacyWidth, r.legacyViewHeight, r.legacyPhoneColumn))
        assertEquals(listOf(0.5f, 320f, 250f), listOf(r.resist, r.maxStretch, r.trigger))
        assertEquals(1600f, r.newPageWidth, 0f)
        // What the phone's views read through Xn and LegacyPage.
        assertEquals(r.sideMargin, Xn.SIDE_MARGIN, 0f); assertEquals(r.legacyPhoneColumn, LegacyPage.PHONE_COLUMN, 0f)
    }
}
