package dev.syncr.prototype.ui

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.compositeOver
import dev.syncr.core.presetThemes
import dev.syncr.core.themePalette
import dev.syncr.prototype.ui.theme.SyncrColors
import dev.syncr.prototype.ui.theme.syncrColors
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.pow

/** Every preset, as the phone draws it: text keeps 4.5:1 on every level of the ladder and quiet text 3:1, as the core has it. */
class ColorContrastTest {
    private fun channel(v: Float): Double = if (v <= 0.03928f) v / 12.92 else ((v + 0.055) / 1.055).pow(2.4)
    private fun luminance(c: Color): Double = 0.2126 * channel(c.red) + 0.7152 * channel(c.green) + 0.0722 * channel(c.blue)
    private fun ratio(a: Color, b: Color): Double {
        val x = luminance(a); val y = luminance(b)
        return (maxOf(x, y) + 0.05) / (minOf(x, y) + 0.05)
    }

    private val all = presetThemes().map { it to syncrColors(themePalette(it), paperDark = it.dark) }
    private fun levels(c: SyncrColors) = listOf("desk" to c.desk, "surface1" to c.surface1, "surface2" to c.surface2, "surface3" to c.surface3)

    @Test fun wordsCanBeReadOnEveryLevelOfEveryPreset() {
        assertTrue(all.size > 2)
        for ((theme, c) in all) {
            for ((level, ground) in levels(c)) for ((name, text, least) in listOf(Triple("ink", c.ink, 4.5), Triple("muted", c.muted, 3.0))) {
                val r = ratio(text, ground)
                assertTrue("${theme.id} $name on $level is $r", r >= least)
            }
            val button = ratio(c.buttonText, c.button)
            assertTrue("${theme.id} button is $button", button >= 4.0)
        }
    }

    @Test fun theSelectedRowIsALightTintOfTheAccentAndStaysReadable() {
        for ((theme, c) in all) {
            assertEquals(c.accent.red, c.selectedFill.red, 0.01f)
            assertTrue(c.selectedFill.alpha < 0.25f)
            // The core does not count the tint as a ground; Solarized's soft text is just under 4.5 on it.
            assertTrue(theme.id, ratio(c.ink, c.selectedFill.compositeOver(c.surface2)) >= 3.5)
        }
    }

    @Test fun thePapersColoursFollowThePaperNotTheTheme() {
        val (theme, _) = all.first { !it.first.dark }
        val dark = syncrColors(themePalette(theme), paperDark = true)
        assertTrue(!dark.dark && dark.paperDark)
        assertTrue(luminance(dark.paper) < 0.1 && luminance(dark.paperDesk) < 0.1)
        // Black ink's mark would be lost on a dark bar over light paper; it takes the theme's kind there.
        val (night, c) = all.first { it.first.id == "syncr-dark" }
        val lightPaper = syncrColors(themePalette(night), paperDark = false)
        assertEquals(Color.White, lightPaper.onChrome { if (it) -0x1 else -0x1000000 })
        assertEquals(Color.White, c.onChrome { if (it) -0x1 else -0x1000000 })
    }
}
