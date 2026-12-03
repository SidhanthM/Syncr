package dev.syncr.prototype.link

import dev.syncr.core.BrushSize
import dev.syncr.core.InkTool
import dev.syncr.core.LinkMessage
import dev.syncr.core.PadPath
import dev.syncr.core.PadPathKind
import dev.syncr.core.PadPathPhase
import dev.syncr.core.PadPathSpace
import dev.syncr.core.PadTool
import dev.syncr.core.PadToolMessage
import dev.syncr.core.PenLook
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** tablet-tools-v1 W on the phone: `tool`, `path`, `history` and what gates them. */
class TabletToolsTest {
    private val sizes = mapOf(InkTool.FOUNTAIN to BrushSize.MEDIUM, InkTool.BALLPOINT to BrushSize.SMALL, InkTool.FINELINER to BrushSize.SMALL, InkTool.HIGHLIGHTER to BrushSize.LARGE)
    private val inks = mapOf(InkTool.FOUNTAIN to "named:INK", InkTool.BALLPOINT to "named:BLUE", InkTool.FINELINER to "oklch:0.62,0.15,25.5", InkTool.HIGHLIGHTER to "named:ORANGE")
    private fun tool(name: PadTool = PadTool.PEN, n: Long = 0) = PadToolMessage(name, PenLook.FOUNTAIN, sizes, inks, false, n)
    private fun path(kind: PadPathKind = PadPathKind.ERASE, phase: PadPathPhase = PadPathPhase.BEGIN) = PadPath(kind, "g1", "n", "s", PadPathSpace.CANVAS, null, listOf(1.5, 2.5), phase)

    @Test fun theStateGoesFirstOnConnectOncePadIsOnAndOnlyChangesAfter() {
        val h = SessionHarness()
        h.session.start(); h.drain()
        h.wishes.tool(tool())
        h.wishes.pad(true)
        h.welcome()
        val sent = h.controls()
        val first = sent.filterIsInstance<LinkMessage.Tool>().single().tool
        assertEquals(1L, first.n)
        assertEquals(PadTool.PEN, first.tool)
        // The same state again is not sent; a change is, with n rising by one.
        h.wishes.tool(tool())
        assertTrue(h.controls().isEmpty())
        h.wishes.tool(tool(PadTool.ERASER))
        val second = (h.controls().single() as LinkMessage.Tool).tool
        assertEquals(2L, second.n); assertEquals(PadTool.ERASER, second.tool)
        h.cleanup()
    }

    @Test fun aReceivedToolIsAdoptedAndNeverEchoedAndOldNumbersAreDropped() {
        val h = SessionHarness()
        h.session.start(); h.drain()
        h.wishes.pad(true)
        h.welcome(); h.drain()
        h.mac(LinkMessage.Tool(tool(PadTool.LASSO, n = 5)))
        assertEquals(listOf(PadTool.LASSO), h.toolsReceived.map { it.tool })
        // The phone's own state catching up to what it just adopted is not sent back.
        h.wishes.tool(tool(PadTool.LASSO))
        assertTrue(h.controls().isEmpty())
        h.mac(LinkMessage.Tool(tool(PadTool.TYPING, n = 5))); h.mac(LinkMessage.Tool(tool(PadTool.TYPING, n = 3)))
        assertEquals(1, h.toolsReceived.size)
        h.mac(LinkMessage.Tool(tool(PadTool.TYPING, n = 6)))
        assertEquals(listOf(PadTool.LASSO, PadTool.TYPING), h.toolsReceived.map { it.tool })
        h.cleanup()
    }

    @Test fun eachChangeSaysTheNewestNumberItHadTakenFromTheMac() {
        val h = SessionHarness()
        h.session.start(); h.drain()
        h.wishes.pad(true)
        h.welcome(); h.drain()
        h.wishes.tool(tool(PadTool.ERASER))
        assertEquals(0L, (h.controls().single() as LinkMessage.Tool).tool.ack)
        h.mac(LinkMessage.Tool(tool(PadTool.LASSO, n = 4)))
        h.wishes.tool(tool(PadTool.TYPING))
        assertEquals(4L, (h.controls().single() as LinkMessage.Tool).tool.ack)
        h.cleanup()
    }

    @Test fun pathsAndHistoryGoOnlyWithTheConnectionAndPad() {
        val h = SessionHarness()
        h.session.start(); h.drain()
        h.session.sendPath(path()); h.session.sendHistory(true)
        assertTrue(h.controls().isEmpty()) // not connected
        h.welcome(); h.drain()
        h.session.sendPath(path()); h.session.sendHistory(true)
        assertTrue(h.controls().isEmpty()) // the pad is not open
        h.wishes.pad(true); h.drain()
        h.session.sendPath(path(phase = PadPathPhase.END)); h.session.sendHistory(true); h.session.sendHistory(false)
        assertEquals(listOf(LinkMessage.Path(path(phase = PadPathPhase.END)), LinkMessage.History(true), LinkMessage.History(false)), h.controls())
        h.cleanup()
    }

    @Test fun aReconnectStartsNumberingAndTakingFromScratch() {
        val h = SessionHarness()
        h.session.start(); h.drain()
        h.wishes.pad(true); h.wishes.tool(tool())
        h.welcome(); h.drain()
        h.mac(LinkMessage.Tool(tool(PadTool.LASSO, n = 9)))
        h.welcome()
        assertEquals(1L, h.controls().filterIsInstance<LinkMessage.Tool>().single().tool.n)
        h.mac(LinkMessage.Tool(tool(PadTool.ERASER, n = 1)))
        assertEquals(PadTool.ERASER, h.toolsReceived.last().tool)
        h.cleanup()
    }
}
