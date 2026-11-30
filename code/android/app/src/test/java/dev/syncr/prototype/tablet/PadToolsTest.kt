package dev.syncr.prototype.tablet

import dev.syncr.core.BrushFamily
import dev.syncr.core.BrushSize
import dev.syncr.core.InkColour
import dev.syncr.core.InkTool as WireInkTool
import dev.syncr.core.Oklch
import dev.syncr.core.PadTool
import dev.syncr.core.PenLook
import dev.syncr.prototype.notes.Ink
import dev.syncr.prototype.notes.InkPreferences
import dev.syncr.prototype.notes.InkTool
import dev.syncr.prototype.ui.ToolState
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class PadToolsTest {
    private val custom = Oklch(0.62f, 0.15f, 25.5f)

    @Test fun theStateTravelsAsTheEditorHoldsIt() {
        val prefs = InkPreferences(penLook = PenLook.BALLPOINT, lassoBox = true).withInk(InkTool.FINELINER, Ink.Custom(custom))
            .withSize(InkTool.HIGHLIGHTER, BrushSize.LARGE).withInk(InkTool.BALLPOINT, Ink.Named(InkColour.BLUE))
        val wire = PadTools.toWire(prefs, ToolState(lasso = true))
        assertEquals(PadTool.LASSO, wire.tool); assertEquals(PenLook.BALLPOINT, wire.pen); assertTrue(wire.lassoBox)
        assertEquals(BrushSize.LARGE, wire.sizes[WireInkTool.HIGHLIGHTER]); assertEquals(BrushSize.MEDIUM, wire.sizes[WireInkTool.FOUNTAIN])
        assertEquals("oklch:0.62,0.15,25.5", wire.inks[WireInkTool.FINELINER]); assertEquals("named:BLUE", wire.inks[WireInkTool.BALLPOINT])
        assertEquals("named:ORANGE", wire.inks[WireInkTool.HIGHLIGHTER])
        assertEquals(WireInkTool.entries.toSet(), wire.inks.keys)
    }

    @Test fun aReceivedStateBecomesThePreferencesAndTheToolChoiceAndTravelsBackUnchanged() {
        val prefs = InkPreferences()
        val sent = PadTools.toWire(InkPreferences(penLook = PenLook.FINELINER).withInk(InkTool.FINELINER, Ink.Custom(custom))
            .withSize(InkTool.FINELINER, BrushSize.SMALL), ToolState(eraser = true))
        val (next, tools) = PadTools.fromWire(sent, prefs, ToolState(barOpen = true))
        assertEquals(PenLook.FINELINER, next.penLook)
        assertEquals(Ink.Custom(custom), next.inkFor(InkTool.FINELINER))
        assertEquals(BrushSize.SMALL, next.sizeFor(InkTool.FINELINER))
        assertTrue(tools.eraser); assertTrue(tools.barOpen) // the bar's own state is the phone's
        assertEquals(PenLook.FINELINER, tools.brush.look)
        assertEquals(sent, PadTools.toWire(next, tools))
    }

    @Test fun penAndHighlighterBecomeTheToolWithTheirRememberedBrush() {
        val wire = PadTools.toWire(InkPreferences(), ToolState())
        val (prefs, highlighter) = PadTools.fromWire(wire.copy(tool = PadTool.HIGHLIGHTER), InkPreferences(), ToolState(eraser = true))
        assertTrue(highlighter.highlighter); assertEquals(BrushFamily.HIGHLIGHTER, highlighter.brush.family)
        assertEquals(InkColour.ORANGE, highlighter.brush.colour)
        val (_, pen) = PadTools.fromWire(wire.copy(tool = PadTool.PEN), prefs, highlighter)
        assertTrue(pen.pen)
        val (_, typing) = PadTools.fromWire(wire.copy(tool = PadTool.TYPING), prefs, pen)
        assertTrue(typing.typing && !typing.eraser && !typing.lasso)
    }
}
