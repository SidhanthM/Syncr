package dev.syncr.prototype.link

import dev.syncr.core.BrushSize
import dev.syncr.core.InkTool
import dev.syncr.core.LinkMessage
import dev.syncr.core.PadTool
import dev.syncr.core.PadToolMessage
import dev.syncr.core.PenLook
import java.io.File
import java.nio.file.Files
import java.util.concurrent.CopyOnWriteArrayList
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Improve v1 A1: what the app wants from the link (viewing, pad, pad wish, frame, tool, pointer) is told to the Mac at welcome and on
 * change in one order. [everyCombinationAtWelcome] and [aScriptOfChanges] compare with `link/wish-replay.txt`, written on the code
 * before A1 (`SYNCR_WRITE_WISH_GOLDEN=1` writes it again), so moving the wishes into one module changes no message and no order.
 */
class WishReplayTest {
    private val sizes = mapOf(InkTool.FOUNTAIN to BrushSize.MEDIUM, InkTool.BALLPOINT to BrushSize.SMALL, InkTool.FINELINER to BrushSize.SMALL, InkTool.HIGHLIGHTER to BrushSize.LARGE)
    private val inks = mapOf(InkTool.FOUNTAIN to "named:INK", InkTool.BALLPOINT to "named:BLUE", InkTool.FINELINER to "named:RED", InkTool.HIGHLIGHTER to "named:ORANGE")
    private fun tool(name: PadTool = PadTool.PEN, n: Long = 0) = PadToolMessage(name, PenLook.FOUNTAIN, sizes, inks, false, n)
    private val rect = CanvasRect(900.0, 700.0, 1600.0, 1000.0)

    // ---- the app's side, in one place: the only lines A1 changes

    private fun SessionHarness.viewing(id: String?) = wishes.viewing(id)
    private fun SessionHarness.pad(on: Boolean) = wishes.pad(on)
    private fun SessionHarness.padWish(w: PadWish?) = wishes.padWish(w)
    private fun SessionHarness.tool(t: PadToolMessage) = wishes.tool(t)
    private fun SessionHarness.pointer(on: Boolean) = wishes.pointer(on)
    /** Before the connection: what the app's store holds from earlier connections. */
    private fun SessionHarness.carried(viewing: String?, pad: Boolean, wish: PadWish?, pointer: Boolean, frame: CanvasRect?, tool: PadToolMessage?) {
        wishes.viewing(viewing); wishes.pad(pad); wishes.padWish(wish); wishes.pointer(pointer); tool?.let { wishes.tool(it) }; frame?.let { wishes.macFrame(it) }
    }

    private fun LinkClient.pad(on: Boolean) = wishes.pad(on)
    private fun LinkClient.padWish(w: PadWish?) = wishes.padWish(w)
    private fun LinkClient.viewing(id: String?) = wishes.viewing(id)
    private fun LinkClient.tool(t: PadToolMessage) = wishes.tool(t)
    private fun LinkClient.pointer(on: Boolean) = wishes.pointer(on)

    // ---- the golden

    private val goldenFile = File("src/test/resources/link/wish-replay.txt")
    private val writing = System.getenv("SYNCR_WRITE_WISH_GOLDEN") == "1"

    private fun compare(section: String, lines: List<String>) {
        val all = if (goldenFile.exists()) goldenFile.readLines() else emptyList()
        val start = all.indexOf("## $section")
        if (writing) {
            val kept = if (start < 0) all else all.subList(0, start) + all.drop(start + 1).dropWhile { !it.startsWith("## ") }
            goldenFile.parentFile.mkdirs()
            goldenFile.writeText((kept + "## $section" + lines).joinToString("\n", postfix = "\n"))
            return
        }
        assertTrue("no section $section in $goldenFile", start >= 0)
        val want = all.drop(start + 1).takeWhile { !it.startsWith("## ") }
        for (i in 0 until maxOf(want.size, lines.size)) assertEquals("$section line ${i + 1}", want.getOrNull(i), lines.getOrNull(i))
    }

    /** A message as text, the tool's maps sorted (the core keeps them in hash maps, so their encoded order is not fixed). */
    private fun render(c: LinkMessage): String = when (c) {
        is LinkMessage.Tool -> c.tool.let { "Tool(tool=${it.tool}, pen=${it.pen}, sizes=${it.sizes.toSortedMap()}, inks=${it.inks.toSortedMap()}, lassoBox=${it.lassoBox}, n=${it.n}, ack=${it.ack})" }
        else -> c.toString()
    }

    /** What the session queued, each message as text (file chunks and ink are not expected here). */
    private fun SessionHarness.sentText(): List<String> {
        val list = ArrayList<String>()
        while (true) {
            val m = scheduler.next() ?: break
            list += if (Wire.kind(m) == Wire.KIND_CONTROL) render(Messages.parse(m)!!) else "kind=${Wire.kind(m)}"
        }
        return list
    }

    @Test fun everyCombinationAtWelcome() {
        val lines = ArrayList<String>()
        val wishes = listOf<PadWish?>(null, PadWish(true, 1.6), PadWish(false, 1.6), PadWish(false, 2.0))
        for (viewing in listOf(null, "n1")) for (pad in listOf(false, true))
            for (wish in wishes) for (frame in listOf(null, rect)) for (t in listOf(null, tool())) for (pointer in listOf(false, true)) {
                val h = SessionHarness()
                try {
                    h.carried(viewing, pad, wish, pointer, frame, t)
                    h.session.start(); h.sentText()
                    h.welcome()
                    val sent = h.sentText().toMutableList()
                    // The pointer is not told at welcome: it goes when the Mac first says it takes pointer input.
                    h.mac(LinkMessage.PointerState(1, true, "ready"))
                    sent += h.sentText().map { "after pointerstate: $it" }
                    lines += "viewing=$viewing pad=$pad wish=$wish frame=${frame != null} tool=${t != null} pointer=$pointer"
                    lines += sent.map { "  $it" }
                } finally { h.cleanup() }
            }
        compare("every combination at welcome", lines)
    }

    @Test fun aScriptOfChanges() {
        val h = SessionHarness()
        val lines = ArrayList<String>()
        fun step(name: String, action: () -> Unit) { action(); lines += name; lines += h.sentText().map { "  $it" } }
        try {
            step("start") { h.session.start() }
            step("welcome") { h.welcome() }
            step("viewing n1") { h.viewing("n1") }
            step("viewing n1 again") { h.viewing("n1") }
            step("pad wish local while the pad is closed") { h.padWish(PadWish(true, 1.6)) }
            step("tool while the pad is closed") { h.tool(tool()) }
            step("pad on") { h.pad(true) }
            step("pad on again") { h.pad(true) }
            step("the same tool") { h.tool(tool()) }
            step("eraser") { h.tool(tool(PadTool.ERASER)) }
            step("pad wish whole") { h.padWish(PadWish(false, 1.6)) }
            step("pad wish local") { h.padWish(PadWish(true, 1.6)) }
            step("the Mac reports a frame") { h.mac(testTarget("mac-note", "mac-sheet", true, frame = rect)) }
            step("viewing none") { h.viewing(null) }
            step("the Mac sends lasso") { h.mac(LinkMessage.Tool(tool(PadTool.LASSO, n = 5))) }
            step("the app takes lasso") { h.tool(tool(PadTool.LASSO)) }
            step("typing") { h.tool(tool(PadTool.TYPING)) }
            step("pad wish none") { h.padWish(null) }
            step("pad wish whole view") { h.padWish(PadWish(false, 2.0)) }
            step("pad off") { h.pad(false) }
            step("tool while closed again") { h.tool(tool(PadTool.PEN)) }
            step("pad wish local while closed") { h.padWish(PadWish(true, 1.6)) }
            step("pad on again") { h.pad(true) }
            step("pointer before the Mac said") { h.pointer(true) }
            step("the Mac takes pointer input") { h.mac(LinkMessage.PointerState(1, true, "ready")) }
            step("pointer off") { h.pointer(false) }
            step("pointer on") { h.pointer(true) }
            step("pointer off before the reconnect") { h.pointer(false) }
            step("the Mac reports a frame again") { h.mac(testTarget("mac-note", "mac-sheet", true, frame = CanvasRect(10.0, 20.0, 300.0, 200.0))) }
            step("a reconnect") { h.reconnect(); h.welcome() }
            step("eraser after the reconnect") { h.tool(tool(PadTool.ERASER)) }
            step("viewing n2") { h.viewing("n2") }
            step("pad off after the reconnect") { h.pad(false) }
        } finally { h.cleanup() }
        compare("a script of changes", lines)
    }

    // ---- through a real client: what outlives a connection

    private val temp: File = Files.createTempDirectory("syncr-wish-").toFile()
    private val macs = ArrayList<FakeMac>()
    private val clients = ArrayList<LinkClient>()
    private val statuses = CopyOnWriteArrayList<SessionStatus>()
    private val targets = CopyOnWriteArrayList<StreamTarget>()
    private val pointers = CopyOnWriteArrayList<PointerStatus>()

    @After fun tearDown() {
        clients.forEach { it.stop(wait = true) }
        macs.forEach { it.close() }
        temp.deleteRecursively()
    }

    private fun client(mac: FakeMac): LinkClient {
        val config = ClientConfig("Test phone", MemoryStore(), NotesFixture(), FakeClock(), temp, FakeOut(), PenFeed(), { }, transport = mac.path,
            staleActiveMs = 30_000, staleMs = 30_000)
        val c = LinkClient(config, { p -> Endpoint("127.0.0.1", mac.port, p.macName, p.macId) }, { event ->
            when (event) {
                is LinkEvent.Status -> statuses += event.status
                is LinkEvent.Target -> targets += event.target
                is LinkEvent.Pointer -> pointers += event.status
                else -> Unit
            }
        })
        clients += c
        c.start()
        mac.pair(c, { statuses.lastOrNull()?.phase })
        return c
    }

    /** The control messages of each connection, split at every hello, pings and pongs left out. */
    private fun FakeMac.byConnection(): List<List<LinkMessage>> {
        val out = ArrayList<MutableList<LinkMessage>>()
        for (c in controls) {
            if (c is LinkMessage.Hello) { out.add(ArrayList()); continue }
            if (c is LinkMessage.Ping || c is LinkMessage.Pong) continue
            out.lastOrNull()?.add(c)
        }
        return out
    }

    /**
     * Everything the phone said on this connection up to a message sent now: `viewing` [marker] goes behind whatever the link had
     * to say already, so once the Mac has it nothing said before is still on its way.
     */
    private fun FakeMac.saidBefore(c: LinkClient, marker: String): List<LinkMessage> {
        c.settle()
        c.viewing(marker)
        assertTrue(await { LinkMessage.Viewing(marker) in controls })
        return byConnection().last().takeWhile { it != LinkMessage.Viewing(marker) }
    }

    @Test fun aReconnectTellsTheMacEverythingAgainInTheSameOrder() {
        val mac = FakeMac().also { macs += it }
        val c = client(mac)
        c.viewing("n1"); c.pad(true); c.padWish(PadWish(true, 1.6)); c.tool(tool(PadTool.ERASER))
        mac.send(testTarget("mac-note", "mac-sheet", true, frame = rect))
        assertTrue("the first connection was told the pad and its tool", mac.await { mac.byConnection().last().any { it is LinkMessage.Tool } })
        assertTrue("the phone has the Mac's pen frame", mac.await { targets.lastOrNull()?.frame != null })
        val n = mac.connections.get()
        mac.drop()
        assertTrue(mac.await(5_000) { mac.connections.get() > n })
        assertTrue("the pen frame is asked for again", mac.await(5_000) { mac.byConnection().last().any { it is LinkMessage.Frame } })
        val again = mac.saidBefore(c, "end").filter { it !is LinkMessage.Notes }
        assertEquals(
            listOf("Viewing", "Pad", "PadMode", "Tool", "Frame"),
            again.map { it::class.simpleName },
        )
        assertEquals(LinkMessage.Viewing("n1"), again[0])
        assertEquals(LinkMessage.Pad(true), again[1])
        assertEquals(LinkMessage.PadMode(true, 1.6), again[2])
        assertEquals(PadTool.ERASER, (again[3] as LinkMessage.Tool).tool.tool)
        assertEquals(LinkMessage.Frame(rect.toWire()), again[4])
    }

    /**
     * The trackpad queue rule ends pointer mode "until the app asks again" (POINTER.md). A reconnect is not the app asking: the
     * Mac's `pointerstate` on the new connection must not turn it back on; Retry (off, then on) does.
     */
    @Test fun aTrackpadThatFellBehindStaysOffAcrossAReconnectUntilTheAppAsksAgain() {
        val mac = FakeMac().also { macs += it }
        val c = client(mac)
        c.pointer(true)
        mac.send(LinkMessage.PointerState(1, true, "ready"))
        assertTrue("pointer mode on", mac.await { mac.controls.contains(LinkMessage.PointerMode(1, true)) })
        // The stream is held while more packets wait than the queue rule allows: it fires, and pointer mode ends.
        mac.path.current!!.hold(300)
        repeat(SendScheduler.POINTER_QUEUE_MAX + 10) { c.pointerInput(PointerInput(click = 1)) }
        assertTrue("the queue rule ended pointer mode", mac.await(3_000) { mac.controls.contains(LinkMessage.PointerMode(1, false)) })
        val n = mac.connections.get()
        val before = mac.controls.size
        mac.drop()
        assertTrue(mac.await(5_000) { mac.connections.get() > n })
        assertTrue("welcomed again", mac.await(5_000) { mac.controls.drop(before).any { it is LinkMessage.Notes } })
        val heard = pointers.size
        mac.send(LinkMessage.PointerState(1, true, "ready"))
        assertTrue("the phone heard the Mac's pointer state", mac.await { pointers.size > heard })
        assertTrue("a reconnect turned pointer mode back on", LinkMessage.PointerMode(1, true) !in mac.saidBefore(c, "end"))
        c.pointer(false); c.pointer(true) // Retry
        assertTrue("Retry turns it on", mac.await(3_000) { mac.controls.drop(before).contains(LinkMessage.PointerMode(1, true)) })
    }

    @Test fun everyAskAgainReachesTheMacAsOffThenOn() {
        val mac = FakeMac().also { macs += it }
        val c = client(mac)
        c.pointer(true)
        mac.send(LinkMessage.PointerState(1, true, "ready"))
        assertTrue("pointer mode on", mac.await { LinkMessage.PointerMode(1, true) in mac.controls })
        repeat(20) { tap ->
            val before = mac.controls.size
            c.wishes.pointerAgain()
            fun said() = mac.controls.drop(before).filterIsInstance<LinkMessage.PointerMode>()
            assertTrue("tap $tap reached the Mac", mac.await(3_000) { said().size >= 2 })
            assertEquals(listOf(LinkMessage.PointerMode(1, false), LinkMessage.PointerMode(1, true)), said())
        }
    }
}
