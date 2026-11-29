package dev.syncr.prototype.notes

import dev.syncr.core.*
import org.junit.Assert.*
import org.junit.Test

/**
 * The pad places the phone's text by where the Mac put it (native pad v1 N.3): lines break where the Mac broke them and sit at the Mac's tops
 * whatever the phone's own pitch is, cards sit in the Mac's rectangles, and text the Mac did not lay out is laid out as before. Host-only (the
 * core's margin layout and text stamp).
 */
class MacPlacementHostTest {
    private val t = TextSceneTest()
    private val text = "alpha beta gamma delta\nsecond\n\nfourth line"
    // The Mac's lines: the first paragraph broken after "beta ", then the others whole. A pitch (80, 70, ...) the phone's own never has.
    private val starts = listOf(0u, 11u, 23u, 30u, 31u)
    private val tops = listOf(260.0, 340.0, 410.0, 470.0, 530.0)

    private fun layout(text: String = this.text, stamp: String = layoutTextStamp(text), starts: List<UInt> = this.starts, tops: List<Double> = this.tops, x: Double = 120.0, w: Double = 1300.0,
        scale: Double = 1.0, id: String = "tb", cards: List<LayoutCard> = emptyList(), extra: List<LayoutBlock> = emptyList()) =
        MacLayout(LinkMessage.Layout("n", "sheet", scale, listOf(LayoutBlock(id, stamp, x, w, starts, tops)) + extra, cards))

    private fun build(note: NoteSnapshot, mac: MacLayout?) = NoteTextSceneBuilder(t.shaper) { null }.build(note, mac = mac)
    private fun doc(text: String = this.text) = t.note(listOf(t.block(text)))
    private fun at(s: NoteTextScene, word: String) = t.texts(s).first { it.text.trim() == word }

    @Test fun linesBreakWhereTheMacBrokeThemAndSitAtItsTops() {
        val s = build(doc(), layout())
        val ascent = MacMetrics.ascent(48f)
        assertEquals("alpha beta ", t.texts(s).first { it.baseline == 260f + ascent }.text)
        for ((word, top) in listOf("alpha beta" to 260f, "gamma delta" to 340f, "second" to 410f, "fourth line" to 530f)) {
            val p = at(s, word)
            assertEquals("$word top", top + ascent, p.baseline, 0.01f)
            assertEquals("$word x", 120f, p.x, 0.01f)
        }
        // The lines the scene reports (what the margin layout and a tap read) are the Mac's.
        assertEquals(starts.map { it.toInt() }, s.lines.map { it.start })
        assertEquals(tops.map { it.toFloat() }, s.lines.map { it.top })
    }

    @Test fun theMacsRoomBetweenLinesIsTheRoomNotThePhonesPitch() {
        // A quote bar fills its line's fragment: from the Mac's top to the Mac's next top.
        val quoted = "> quoted words\nnext"
        val s = build(doc(quoted), layout(quoted, starts = listOf(0u, 15u), tops = listOf(260.0, 411.0)))
        val bar = s.prims.filterIsInstance<Prim.Fill>().first { it.tok == Tok.SEPARATOR }
        assertEquals(260f + 4f, bar.y, 0.01f)
        assertEquals(411f - 260f - 8f, bar.h, 0.01f)
    }

    @Test fun anotherTextFallsBackToThePhonesOwnLayoutForTheBlock() {
        val plain = build(doc(), null)
        val stale = build(doc(), layout(stamp = layoutTextStamp("the Mac laid out other words")))
        assertEquals(t.texts(plain).map { Triple(it.text, it.x, it.baseline) }, t.texts(stale).map { Triple(it.text, it.x, it.baseline) })
        // The same words in another block's name are not the Mac's either.
        val other = build(doc(), layout(id = "someone-else"))
        assertEquals(t.texts(plain).map { it.baseline }, t.texts(other).map { it.baseline })
    }

    @Test fun aNoteTheLayoutIsNotAboutIsLaidOutByThePhone() {
        val plain = build(doc(), null)
        val message = layout().message.copy(note = "another")
        assertEquals(t.texts(plain).map { it.baseline }, t.texts(build(doc(), MacLayout(message))).map { it.baseline })
    }

    @Test fun aLineTheMacHasNoLineForFollowsTheLastPlacedOne() {
        // The Mac sent only the first three lines (its limit): the rest carries on from them, laid out by the phone.
        val s = build(doc(), layout(starts = starts.take(3), tops = tops.take(3)))
        val ascent = MacMetrics.ascent(48f)
        assertEquals(410f + ascent, at(s, "second").baseline, 0.01f)
        val third = at(s, "fourth line").baseline
        assertTrue("below the last placed line", third > 410f + ascent + 100f)
    }

    @Test fun theMacsTextSizeScalesTheGlyphsNotTheirPlaces() {
        val s = build(doc(), layout(scale = 1.3))
        assertEquals(48f * 1.3f, at(s, "second").attr.size, 0.01f)
        assertEquals(410f + MacMetrics.ascent(48f * 1.3f), at(s, "second").baseline, 0.01f)
    }

    @Test fun aMarginNoteSitsInTheMacsRectangleAndTakesNoRoomInTheLanes() {
        val items = listOf(
            t.item("anchor", CompanionBody.Anchor(AnchorTarget.Text("tb", 0u, 5u, false))),
            t.item("m", CompanionBody.MarginNote("anchor", MarginKind.EXPLANATION, "Think of a hash map.", "staff", MarginState.OPEN, emptyList())),
            t.item("m2", CompanionBody.MarginNote("anchor", MarginKind.EXPLANATION, "Not placed by the Mac.", "staff", MarginState.OPEN, emptyList())),
        )
        val note = t.note(listOf(t.block(text)), items)
        val s = build(note, layout(cards = listOf(LayoutCard("m", -1100.0, 300.5, 1000.0, 146.0))))
        val card = at(s, "Think of a hash map.")
        assertEquals(-1100f + 56f, card.x, 0.01f)
        val box = s.items.getValue("m")
        assertEquals(listOf(-1100f, 300.5f, 1000f, 146f), listOf(box.x, box.y, box.w, box.h))
        val dot = s.prims.filterIsInstance<Prim.Fill>().first { it.w == 20f && it.h == 20f && it.x == -1100f }
        assertEquals(300.5f + 26f, dot.y, 0.01f)
        // The one the Mac sent nothing for is placed by the phone's own lanes.
        assertTrue(at(s, "Not placed by the Mac.").x > 1300f)
    }

    @Test fun anAnswerCardShowsTheAnswerInTheMacsRectangle() {
        val items = listOf(
            t.item("anchor", CompanionBody.Anchor(AnchorTarget.Text("tb", 0u, 5u, false))),
            t.item("q", CompanionBody.ThreadMessage("anchor", 0u, MessageWho.YOU, "How?", emptyList())),
            t.item("a", CompanionBody.ThreadMessage("anchor", 1u, MessageWho.COMPANION, "Use a map.", emptyList())),
        )
        val note = t.note(listOf(t.block(text)), items)
        val s = build(note, layout(cards = listOf(LayoutCard("anchor", 120.0, 700.0, 1300.0, 189.0))))
        assertTrue("the question is not in the Mac's card", t.texts(s).none { it.text == "How?" })
        val answer = at(s, "Use a map.")
        assertTrue(answer.x >= 120f && answer.baseline > 700f && answer.baseline < 700f + 189f)
        val box = s.items.getValue("anchor")
        assertEquals(listOf(120f, 700f, 1300f, 189f), listOf(box.x, box.y, box.w, box.h))
        // With the document's words changed (a copy behind the Mac), the card is back where the phone puts it, question included.
        val behind = build(t.note(listOf(t.block(text + " more")), items), layout(cards = listOf(LayoutCard("anchor", 120.0, 700.0, 1300.0, 189.0))))
        assertTrue(t.texts(behind).any { it.text == "How?" })
        assertNotEquals(700f, behind.items.getValue("anchor").y)
    }

    @Test fun aFreeBlockIsPlacedByItsOwnLines() {
        val free = t.block("one two three\nfour", width = 700f, role = TextRole.FREE, x = 300f, y = 2000f).copy(id = "free")
        val mac = layout(extra = listOf(LayoutBlock("free", layoutTextStamp("one two three\nfour"), 305.0, 700.0, listOf(0u, 14u), listOf(2100.0, 2190.0))))
        val s = build(t.note(listOf(t.block(text), free)), mac)
        assertEquals(2190f + MacMetrics.ascent(48f), at(s, "four").baseline, 0.01f)
        assertEquals(305f, at(s, "four").x, 0.01f)
        assertEquals(260f + MacMetrics.ascent(48f), t.texts(s).first { it.text == "alpha beta " }.baseline, 0.01f)
    }

    @Test fun theNotesScreenIsUntouched() {
        // Built the way the notes screen builds it (no layout), nothing of the Mac's is in the scene.
        val s = NoteTextSceneBuilder(t.shaper) { null }.build(doc())
        assertEquals(100f, at(s, "second").x, 0.01f)
        assertEquals(listOf(260f, 342f, 424f, 506f), s.lines.map { it.top })
    }

    @Test fun theLayoutMessageBecomesTheSameLayoutWhenDecodedFromTheWire() {
        val sent = layout().message
        val back = decodeLinkMessage(encodeLinkMessage(sent)).message as LinkMessage.Layout
        assertEquals(sent, back)
        assertEquals(MacLayout(sent).key, MacLayout(back).key)
    }
}
