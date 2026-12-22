package dev.syncr.prototype.ui

import dev.syncr.core.ThemeColour
import dev.syncr.core.presetThemes
import dev.syncr.core.themeColour
import dev.syncr.prototype.ui.theme.PaperChoice
import dev.syncr.prototype.ui.theme.ThemeChoices
import dev.syncr.prototype.ui.theme.ThemeFiles
import dev.syncr.prototype.ui.theme.paperIsDark
import dev.syncr.prototype.ui.theme.withHex
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

class ThemeStoreTest {
    @get:Rule val folder = TemporaryFolder()

    @Test fun automaticPaperFollowsThePairedMacElseTheThemesMark() {
        for (themeDark in listOf(true, false)) {
            assertEquals(themeDark, paperIsDark(PaperChoice.AUTOMATIC, paired = false, macDark = null, themeDark = themeDark))
            // Paired, but the Mac has not said (an older one).
            assertEquals(themeDark, paperIsDark(PaperChoice.AUTOMATIC, paired = true, macDark = null, themeDark = themeDark))
            // Forgotten: what it said no longer counts.
            assertEquals(themeDark, paperIsDark(PaperChoice.AUTOMATIC, paired = false, macDark = !themeDark, themeDark = themeDark))
            assertEquals(!themeDark, paperIsDark(PaperChoice.AUTOMATIC, paired = true, macDark = !themeDark, themeDark = themeDark))
        }
    }

    @Test fun theOverrideWinsOverTheMacAndTheTheme() {
        assertEquals(true, paperIsDark(PaperChoice.DARK, paired = true, macDark = false, themeDark = false))
        assertEquals(false, paperIsDark(PaperChoice.LIGHT, paired = true, macDark = true, themeDark = true))
    }

    @Test fun aThemeIsKeptInAFileAndABrokenOneIsSkippedAndLeftAlone() {
        val dir = folder.newFolder("themes")
        val files = ThemeFiles(dir)
        val mine = presetThemes().first().copy(id = ThemeFiles.freshId(), name = "Mine")
        files.write(mine)
        val broken = File(dir, "custom-0.json").apply { writeText("{\"syncr_theme\": 1, \"name\":") }
        File(dir, "notes.txt").writeText("not ours")
        assertEquals(listOf(mine), files.list())
        assertTrue(broken.exists())
        files.delete(mine.id)
        assertEquals(emptyList<Any>(), files.list())
        assertTrue(broken.exists())
    }

    @Test fun anInvalidHexChangesNothing() {
        val theme = presetThemes().first()
        for (bad in listOf("", "#", "#12345", "salmon", "#ddd4of")) assertNull(bad, withHex(theme, ThemeColour.ACCENT, bad))
        assertEquals(0xff112233u, themeColour(withHex(theme, ThemeColour.ACCENT, "#112233")!!, ThemeColour.ACCENT))
    }

    @Test fun addMakesAThemeOfItsKindFromSyncrsOwnAndLeavesThePresetsAlone() {
        val choices = ThemeChoices()
        for (dark in listOf(true, false)) {
            val own = choices.presets.first { it.id == if (dark) "syncr-dark" else "syncr-light" }
            val new = choices.newCustom(dark)
            assertEquals(dark, new.dark)
            assertEquals(if (dark) "My dark theme" else "My light theme", new.name)
            assertTrue(new.id.startsWith(ThemeFiles.PREFIX))
            assertEquals(own.colours, new.colours)
            val kept = choices.copy(custom = listOf(new)).chosen(new)
            assertEquals(new, kept.theme(dark))
            assertEquals(presetThemes(), kept.presets)
        }
    }

    @Test fun aChoiceThatIsGoneOrChangedKindFallsBackToTheDefault() {
        val choices = ThemeChoices(darkId = "custom-gone", lightId = "gruvbox-dark")
        assertEquals("syncr-dark", choices.theme(true).id)
        assertEquals("syncr-light", choices.theme(false).id)
        val nord = choices.presets.first { it.id == "nord" }
        assertEquals("nord", choices.chosen(nord).theme(true).id)
    }
}
