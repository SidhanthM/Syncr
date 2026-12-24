package dev.syncr.prototype.ui

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** The one page of Settings: where a row's control goes, and what Find keeps. */
class SettingsRowsTest {
    @Test fun aControlStandsBesideItsNameUntilThereIsNoRoom() {
        assertTrue(fitsBeside(width = 320, control = 60, gap = 10, name = 100, least = 112))
        // A long name wraps beside its control rather than sending it under.
        assertTrue(fitsBeside(width = 320, control = 180, gap = 10, name = 220, least = 112))
        // Large text: the choices and the name's floor have both grown.
        assertFalse(fitsBeside(width = 320, control = 250, gap = 10, name = 330, least = 168))
        // A short name needs only its own width.
        assertTrue(fitsBeside(width = 320, control = 250, gap = 10, name = 60, least = 168))
    }

    @Test fun aScrollThatStartsOnASliderIsNotASlide() {
        val slop = 18f
        assertEquals(SliderTouch.LEAVE, sliderTouch(dx = 6f, dy = -30f, lifted = false, slop = slop))
        // A quick flick that lifts in the same event is still a scroll, not a tap.
        assertEquals(SliderTouch.LEAVE, sliderTouch(dx = 0f, dy = 40f, lifted = true, slop = slop))
        assertEquals(SliderTouch.SLIDE, sliderTouch(dx = -30f, dy = 6f, lifted = false, slop = slop))
        assertEquals(SliderTouch.WAIT, sliderTouch(dx = 4f, dy = 4f, lifted = false, slop = slop))
        assertEquals(SliderTouch.TAP, sliderTouch(dx = 4f, dy = 4f, lifted = true, slop = slop))
    }

    @Test fun aTallRowKeepsAirAboveAndBelowItsWords() {
        assertEquals(48, rowHeight(words = 18, control = 48, beside = true, touch = 48, air = 8))
        assertEquals(64, rowHeight(words = 48, control = 48, beside = true, touch = 48, air = 8))
        assertEquals(8 + 33 + 48, rowHeight(words = 33, control = 48, beside = false, touch = 48, air = 8))
    }

    @Test fun findKeepsTheRowsThatMatchAndDropsEmptyGroups() {
        val groups = listOf("Appearance" to listOf("Light theme Gruvbox", "Paper Automatic Light Dark"), "Ink" to listOf("Pressure Even"))
        fun find(query: String) = found(groups, query) { it }
        assertEquals(groups, find(""))
        assertEquals(listOf("Appearance" to listOf("Light theme Gruvbox", "Paper Automatic Light Dark")), find(" light "))
        assertEquals(listOf("Ink" to listOf("Pressure Even")), find("ink"))  // the group's name finds its rows
        assertEquals(emptyList<Pair<String, List<String>>>(), find("bluetooth"))
    }
}
