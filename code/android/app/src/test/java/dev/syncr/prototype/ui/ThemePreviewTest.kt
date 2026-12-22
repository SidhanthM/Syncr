package dev.syncr.prototype.ui

import androidx.compose.ui.geometry.Offset
import dev.syncr.core.ThemeColour
import dev.syncr.core.presetThemes
import dev.syncr.prototype.ui.theme.withHex
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ThemePreviewTest {
    @Test fun everyColourHasAPartThatItChangesAndEveryPartLiesInside() {
        for (theme in presetThemes()) {
            val parts = themePreview(theme)
            for (colour in ThemeColour.entries) {
                val changed = themePreview(withHex(theme, colour, "#123456")!!)
                assertTrue("${theme.id} $colour", parts.indices.any { parts[it].colour == colour && parts[it] != changed[it] })
            }
            for (part in parts) {
                val r = part.rect
                assertTrue("$r", r.left >= 0f && r.top >= 0f && r.right <= PREVIEW_WIDTH && r.bottom <= PREVIEW_HEIGHT && !r.isEmpty)
            }
        }
    }

    @Test fun theSmallestPartUnderATapWins() {
        val parts = themePreview(presetThemes().first())
        fun at(x: Float, y: Float) = previewPartAt(parts, Offset(x, y))?.colour
        assertEquals(ThemeColour.SIDEBAR, at(4f, 100f))
        assertEquals(ThemeColour.PANEL, at(14f, 100f))
        assertEquals(ThemeColour.ACCENT, at(34f, 164f))
        assertEquals(ThemeColour.TEXT, at(42f, 164f))
        assertEquals(ThemeColour.DISCONNECTED, at(170f, 165f))
        assertEquals(ThemeColour.BUTTON, at(280f, 165f))
        // The paper is nobody's to change.
        assertNull(at(20f, 100f))
        assertNull(previewPartAt(parts, Offset(150f, 100f)))
        assertNotEquals(ThemeColour.RAISED, at(34f, 164f))
    }
}
