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
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** tablet-tools-v1 W on the phone: the capability, `tool`, `path`, `history` and what gates them. */
class TabletToolsTest {
    private val sizes = mapOf(InkTool.FOUNTAIN to BrushSize.MEDIUM, InkTool.BALLPOINT to BrushSize.SMALL, InkTool.FINELINER to BrushSize.SMALL, InkTool.HIGHLIGHTER to BrushSize.LARGE)
    private val inks = mapOf(InkTool.FOUNTAIN to "named:INK", InkTool.BALLPOINT to "named:BLUE", InkTool.FINELINER to "oklch:0.62,0.15,25.5", InkTool.HIGHLIGHTER to "named:ORANGE")
    private fun tool(name: PadTool = PadTool.PEN, n: Long = 0) = PadToolMessage(name, PenLook.FOUNTAIN, sizes, inks, false, n)
    private fun path(kind: PadPathKind = PadPathKind.ERASE, phase: PadPathPhase = PadPathPhase.BEGIN) = PadPath(kind, "g1", "n", "s", PadPathSpace.CANVAS, null, listOf(1.5, 2.5), phase)

    @Test fun helloOffersToolsAtV1AndWelcomeSettlesIt() {
        val h = SessionHarness()
        h.session.start()
        assertTrue((h.controls().single() as LinkMessage.Hello).tools)
        h.welcomeTools()
        assertEquals(true, h.toolsOn)
        h.cleanup()

        val plain = SessionHarness()
        plain.session.start(); plain.drain()
        plain.welcomeV1()
        assertEquals(false, plain.toolsOn)
        plain.cleanup()
    }

    @Test fun nothingIsSentWithoutToolsOnBothSides() {
        val h = SessionHarness()
        h.session.start(); h.drain()
        h.welcomeV1(); h.drain()
        h.session.setPad(true); h.drain()
        h.session.setTool(tool()); h.session.sendPath(path()); h.session.sendHistory(false)
        assertTrue(h.controls().isEmpty())
        h.cleanup()
    }

    @Test fun theStateGoesFirstOnConnectOncePadIsOnAndOnlyChangesAfter() {
        val h = SessionHarness()
        h.session.start(); h.drain()
        h.session.setTool(tool())
        h.session.setPad(true)
        h.welcomeTools()
        val sent = h.controls()
        val first = sent.filterIsInstance<LinkMessage.Tool>().single().tool
        assertEquals(1L, first.n)
        assertEquals(PadTool.PEN, first.tool)
        // The same state again is not sent; a change is, with n rising by one.
        h.session.setTool(tool())
        assertTrue(h.controls().isEmpty())
        h.session.setTool(tool(PadTool.ERASER))
        val second = (h.controls().single() as LinkMessage.Tool).tool
        assertEquals(2L, second.n); assertEquals(PadTool.ERASER, second.tool)
        h.cleanup()
    }

    @Test fun aReceivedToolIsAdoptedAndNeverEchoedAndOldNumbersAreDropped() {
        val h = SessionHarness()
        h.session.start(); h.drain()
        h.session.setPad(true)
        h.welcomeTools(); h.drain()
        h.mac(LinkMessage.Tool(tool(PadTool.LASSO, n = 5)))
        assertEquals(listOf(PadTool.LASSO), h.toolsReceived.map { it.tool })
        // The phone's own state catching up to what it just adopted is not sent back.
        h.session.setTool(tool(PadTool.LASSO))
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
        h.session.setPad(true)
        h.welcomeTools(); h.drain()
        h.session.setTool(tool(PadTool.ERASER))
        assertEquals(0L, (h.controls().single() as LinkMessage.Tool).tool.ack)
        h.mac(LinkMessage.Tool(tool(PadTool.LASSO, n = 4)))
        h.session.setTool(tool(PadTool.TYPING))
        assertEquals(4L, (h.controls().single() as LinkMessage.Tool).tool.ack)
        h.cleanup()
    }

    @Test fun pathsAndHistoryGoOnlyWithTheConnectionPadAndCapability() {
        val h = SessionHarness()
        h.session.start(); h.drain()
        h.session.sendPath(path()); h.session.sendHistory(true)
        assertTrue(h.controls().isEmpty()) // not connected
        h.welcomeTools(); h.drain()
        h.session.sendPath(path()); h.session.sendHistory(true)
        assertTrue(h.controls().isEmpty()) // the pad is not open
        h.session.setPad(true); h.drain()
        h.session.sendPath(path(phase = PadPathPhase.END)); h.session.sendHistory(true); h.session.sendHistory(false)
        assertEquals(listOf(LinkMessage.Path(path(phase = PadPathPhase.END)), LinkMessage.History(true), LinkMessage.History(false)), h.controls())
        h.cleanup()
    }

    @Test fun aReconnectStartsNumberingAndTakingFromScratch() {
        val h = SessionHarness()
        h.session.start(); h.drain()
        h.session.setPad(true); h.session.setTool(tool())
        h.welcomeTools(); h.drain()
        h.mac(LinkMessage.Tool(tool(PadTool.LASSO, n = 9)))
        h.welcomeTools()
        assertEquals(1L, h.controls().filterIsInstance<LinkMessage.Tool>().single().tool.n)
        h.mac(LinkMessage.Tool(tool(PadTool.ERASER, n = 1)))
        assertEquals(PadTool.ERASER, h.toolsReceived.last().tool)
        h.cleanup()
    }

    @Test fun badToolFieldsAreIgnoredAndUnknownEntriesDropped() {
        fun parse(json: String) = Messages.parse(byteArrayOf(Wire.KIND_CONTROL.toByte()) + json.toByteArray())
        assertNull(parse("""{"t":"nonsense"}"""))
        val ok = (parse("""{"t":"tool","tool":"pen","pen":"fountain","sizes":{"fountain":"large","laser":"small","fineliner":"huge"},"inks":{"fountain":"named:RED","x":"named:RED","ballpoint":"rgb:1"},"lassoBox":true,"n":4}""") as LinkMessage.Tool).tool
        assertEquals(mapOf(InkTool.FOUNTAIN to BrushSize.LARGE), ok.sizes)
        assertEquals(mapOf(InkTool.FOUNTAIN to "named:RED"), ok.inks)
        assertTrue(ok.lassoBox)
        // An addition that does not read is ignored, never a reason to close the link (the Mac's rule, now the phone's too).
        for (bad in listOf(
            """{"t":"tool","tool":"brush","pen":"fountain","sizes":{},"inks":{},"n":1}""",
            """{"t":"tool","tool":"pen","pen":"quill","sizes":{},"inks":{},"n":1}""",
            """{"t":"tool","tool":"pen","pen":"fountain","sizes":{},"inks":{}}""",
            """{"t":"path","kind":"erase","id":"a","note":"n","sheet":"s","space":"canvas","pts":[1],"phase":"begin"}""",
            """{"t":"path","kind":"erase","id":"a","note":"n","sheet":"s","space":"canvas","pts":["a","b"],"phase":"begin"}""",
            """{"t":"path","kind":"zoom","id":"a","note":"n","sheet":"s","space":"canvas","pts":[],"phase":"begin"}""",
            """{"t":"path","kind":"erase","id":"a","note":"n","sheet":"s","space":"canvas","pts":[],"phase":"later"}""",
            """{"t":"history"}""",
        )) assertNull("accepted: $bad", parse(bad))
        assertFalse(LinkMessage.Path(PadPath(PadPathKind.ERASE, "a", "n", "s", PadPathSpace.VIEW, 12, emptyList(), PadPathPhase.CANCEL)).json().containsKey("rev").not())
    }
}
