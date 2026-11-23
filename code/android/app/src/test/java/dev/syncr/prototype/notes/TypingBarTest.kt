package dev.syncr.prototype.notes

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Flow I.3 and I.4: when the typing bar shows, and the order Back works through. */
class TypingBarTest {
    @Test fun showsOnlyWhileEditingWithTheKeyboardUp() {
        assertTrue(TypingBar.visible(editing = true, imeVisible = true, hardwareKeyboard = false))
        assertFalse(TypingBar.visible(true, false, false))
        assertFalse(TypingBar.visible(false, true, false))
    }
    @Test fun aHardwareKeyboardKeepsItAtTheBottomEdge() {
        assertTrue(TypingBar.visible(true, false, true))
        assertFalse(TypingBar.visible(false, false, true))
    }
    @Test fun itRisesAndFallsWithTheKeyboard() {
        assertEquals(0f, TypingBar.lift(0, 800, false), 0f)
        assertEquals(0.5f, TypingBar.lift(400, 800, false), 0f)
        assertEquals(1f, TypingBar.lift(800, 800, false), 0f)
        assertEquals(0f, TypingBar.lift(0, 0, false), 0f)
        assertEquals(1f, TypingBar.lift(0, 0, true), 0f)
    }
    @Test fun storesWhatWasTypedWhenTheKeyboardGoesAway() {
        assertTrue(TypingBar.flushOnHide(true, false, true))
        assertFalse(TypingBar.flushOnHide(false, false, true))
        assertFalse(TypingBar.flushOnHide(true, true, true))
        assertFalse(TypingBar.flushOnHide(true, false, false))
    }

    @Test fun backWorksDownTheLadderOneRungAtATime() {
        var s = BackState(menu = true, style = true, selection = true, tools = true, keyboard = true, editing = true)
        val seen = mutableListOf<BackStep>()
        while (true) {
            val step = BackLadder.next(s); seen += step
            if (step == BackStep.LEAVE) break
            s = when (step) {
                BackStep.CLOSE_MENU -> s.copy(menu = false)
                BackStep.CLOSE_STYLE -> s.copy(style = false)
                BackStep.DESELECT -> s.copy(selection = false)
                BackStep.FOLD_TOOLS -> s.copy(tools = false)
                BackStep.HIDE_KEYBOARD -> s.copy(keyboard = false)
                BackStep.END_EDITING -> s.copy(editing = false)
                BackStep.LEAVE -> s
            }
        }
        assertEquals(listOf(BackStep.CLOSE_MENU, BackStep.CLOSE_STYLE, BackStep.DESELECT, BackStep.FOLD_TOOLS,
            BackStep.HIDE_KEYBOARD, BackStep.END_EDITING, BackStep.LEAVE), seen)
    }
    @Test fun withNothingOpenBackLeaves() = assertEquals(BackStep.LEAVE, BackLadder.next(BackState()))
    @Test fun anEditingSessionWithoutAKeyboardEndsOnTheFirstBack() =
        assertEquals(BackStep.END_EDITING, BackLadder.next(BackState(editing = true)))

    @Test fun theBubbleShowsWheneverTheBarIsAway() {
        assertTrue(TypingBar.bubbleVisible(editing = false, barShown = false))
        assertTrue(TypingBar.bubbleVisible(editing = false, barShown = true))
        assertFalse(TypingBar.bubbleVisible(editing = true, barShown = true))
        assertTrue(TypingBar.bubbleVisible(editing = true, barShown = false)) // keyboard hidden, session alive
    }
}
