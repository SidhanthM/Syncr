package dev.syncr.prototype.editor

import dev.syncr.prototype.notes.CanvasScene
import dev.syncr.prototype.notes.InkStyles
import dev.syncr.prototype.notes.Thickness
import dev.syncr.prototype.notes.brushWidth
import dev.syncr.prototype.ui.TypingThrottle
import dev.syncr.core.Brush
import dev.syncr.core.BrushFamily
import dev.syncr.core.BrushSize
import dev.syncr.core.InkColour
import org.junit.Assert.*
import org.junit.Test

/** The phone reads the core's slash table, typing throttle and ink numbers (deepen-link v2 Y.2, Y.3). */
class SharedNumbersTest {
    @Test fun everyCommandInTheCoreTableHasAnActionHere() {
        val names = dev.syncr.core.slashCommands().map { it.name }
        assertEquals(names.toSet(), Slash.actions.keys)
        assertEquals(names, Slash.commands.map { it.name })
        assertEquals(23, names.size)
    }

    @Test fun everyCommandRunsAndLeavesNoTokenBehind() {
        for (cmd in Slash.commands) {
            val text = "x /${cmd.name}"
            val s = TextSel(text, text.length)
            val token = requireNotNull(Slash.token(s.text, s.start)) { cmd.name }
            val out = Slash.run(s, token, cmd, "2026-11-16", "14:05")
            assertFalse(cmd.name, out.edit.text.contains("/${cmd.name}"))
            assertNotEquals(cmd.name, text, out.edit.text)
        }
    }

    @Test fun theThrottleIsTheCoresNumbers() {
        assertEquals(150L, TypingThrottle.MIN_GAP_MS)
        assertEquals(250L, TypingThrottle.MAX_WAIT_MS)
    }

    @Test fun inkNumbersAreTheOnesTheAppUsedToType() {
        assertEquals(0.018f, InkStyles.SPEED_DAMPING_SECONDS, 0f)
        assertArrayEquals(floatArrayOf(0.25f, 0.5f, 0.6f, 1f), InkStyles.PRESSURE_CURVE, 0f)
        assertEquals(12f, CanvasScene.ERASER_RADIUS, 0f)
        fun width(family: BrushFamily, size: BrushSize) = brushWidth(Brush(family, size, InkColour.INK))
        assertEquals(listOf(2f, 4f, 8f), BrushSize.entries.sortedBy { it.ordinal }.map { width(BrushFamily.PEN, it) })
        assertEquals(40f, width(BrushFamily.HIGHLIGHTER, BrushSize.LARGE), 0f)
        assertEquals(BrushSize.LARGE, Thickness.sizeFor(BrushSize.MEDIUM, 2f))
    }
}
