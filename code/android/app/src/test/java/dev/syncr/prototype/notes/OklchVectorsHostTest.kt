package dev.syncr.prototype.notes

import dev.syncr.core.Oklch
import dev.syncr.prototype.ui.theme.NotePalette
import java.io.File
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** The phone's theme and snap rules over the core's OKLCH. The conversion itself is tested in the core against the same file. */
class OklchVectorsHostTest {
    private val root = JSONObject(File("../../shared/colour/oklch-v1.json").canonicalFile.readText())

    private fun ink(j: JSONObject) = Oklch(j.getDouble("l").toFloat(), j.getDouble("c").toFloat(), j.getDouble("h").toFloat())

    @Test fun nearBlackAndNearWhiteGreysFollowTheTheme() {
        val vectors = root.getJSONArray("theme")
        for (n in 0 until vectors.length()) {
            val v = vectors.getJSONObject(n)
            val ink = ink(v)
            val light = ink.strokeArgb(dark = false)
            val dark = ink.strokeArgb(dark = true)
            if (v.getBoolean("theme_ink")) {
                assertEquals(v.toString(), NotePalette.ink(false), light)
                assertEquals(v.toString(), NotePalette.ink(true), dark)
            } else {
                assertEquals(v.toString(), light, dark) // exactly as chosen in both themes
                assertEquals(v.toString(), ink.toArgb(), light)
            }
        }
    }

    @Test fun theSnapReducesChromaOnlyAndTheFieldEdgeIsTheSnap() {
        val far = Oklch(0.7f, 0.3f, 200f)
        val snapped = OklchInk.snapToGamut(far)
        assertEquals(far.l, snapped.l, 0f)
        assertEquals(far.h, snapped.h, 0f)
        // Snapping again changes nothing: the edge is drawable.
        assertTrue(snapped.c < far.c && OklchInk.snapToGamut(snapped).c >= snapped.c - 1e-4f)
        assertEquals(OklchInk.maxChroma(far.l, far.h), snapped.c, 1e-3f)
    }
}
