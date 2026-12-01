package dev.syncr.prototype.notes

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ToolWheelTest {
    private fun wheel() = ToolWheel(arm = 88f, slotRadius = 26f, centreRadius = 28f, outerRadius = 128f).also { it.open(500f, 600f, 1080f, 2000f) }

    @Test fun opensRoundThePenAndStaysOnScreen() {
        val w = wheel()
        assertEquals(500f, w.cx); assertEquals(600f, w.cy)
        w.open(10f, 1990f, 1080f, 2000f)
        assertEquals(128f, w.cx); assertEquals(2000f - 128f, w.cy)
    }

    @Test fun aTapOfTheButtonIsThePenEvenWithHoverJitter() {
        val w = wheel()
        assertEquals(WheelTool.PEN, w.aim(500f, 600f))
        assertEquals(WheelTool.PEN, w.aim(520f, 615f))
    }

    @Test fun theDirectionChoosesTheSpokeHoweverFarThePenWent() {
        val w = wheel()
        assertEquals(WheelTool.ERASER, w.aim(450f, 610f))
        assertEquals(WheelTool.ERASER, w.aim(-300f, 640f)) // a flick well past the eraser
        assertEquals(WheelTool.LASSO, w.aim(560f, 590f))
        assertEquals(WheelTool.HIGHLIGHTER, w.aim(510f, 540f))
        assertEquals(WheelTool.TYPE, w.aim(490f, 700f))
    }

    @Test fun proximityGrowsFromTheMiddleToTheSlot() {
        val w = wheel()
        assertEquals(0f, w.proximity(WheelTool.LASSO, 500f, 600f), 1e-4f)
        assertEquals(1f, w.proximity(WheelTool.LASSO, 588f, 600f), 1e-4f)
        val half = w.proximity(WheelTool.LASSO, 545f, 600f)
        assertTrue(half > 0f && half < 1f)
    }

    @Test fun aTouchPicksByDirectionInsideAndDismissesOutside() {
        val w = wheel()
        assertEquals(WheelTool.LASSO, w.pick(570f, 580f))
        assertNull(w.pick(800f, 600f))
    }
}
