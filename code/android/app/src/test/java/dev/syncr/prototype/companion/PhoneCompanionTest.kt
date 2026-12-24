package dev.syncr.prototype.companion

import org.junit.Assert.*
import org.junit.Test

class PhoneCompanionTest {
    @Test fun offsetsForTheCoreCountUtf8Bytes() {
        val text = "😀 café then"
        assertEquals(0u, PhoneCompanion.utf8Offset(text, 0))
        assertEquals(11u, PhoneCompanion.utf8Offset(text, text.indexOf("then"))) // 4 + 1 + 5 + 1
    }

    private val note = "# Lagrangians\n\nL = T - V, then vary the action.\n\n\nWhy is the sign of V negative here?\n"

    private fun passage(start: Int, end: Int = start) = PhoneCompanion.passage(note, start, end)?.let { note.substring(it.start, it.end) }

    @Test fun passageIsTheSelectionElseTheParagraphAtTheCaretElseTheNearestBefore() {
        val a = note.indexOf("vary")
        assertEquals("vary the action", passage(a, a + 15))
        assertEquals("L = T - V, then vary the action.", passage(a))
        // A blank line: the paragraph before it. The very start: the first paragraph.
        assertEquals("L = T - V, then vary the action.", passage(note.indexOf("\n\n\n") + 2))
        assertEquals("# Lagrangians", passage(0))
        assertEquals("Why is the sign of V negative here?", passage(note.length))
        assertEquals("Why is the sign of V negative here?", passage(note.length + 50, -3))
        // A selection of spaces only falls back to the paragraph; no words at all is no passage.
        assertEquals("first", PhoneCompanion.passage("\n\n  first\n", 0, 2)?.let { "\n\n  first\n".substring(it.start, it.end) })
        assertNull(PhoneCompanion.passage("", 0, 0)); assertNull(PhoneCompanion.passage(" \n \n", 1, 1))
    }

    @Test fun theFirstLineDecidesWhetherThereIsADrawing() {
        fun read(answer: String, whole: Boolean = false) = PhoneCompanion.decided(answer, whole).let { it.about to it.words }
        val line = "{\"type\":\"sketch\",\"about\":\"Drawing a kite\"}"
        assertEquals(null to "A kite", read("A kite"))
        assertEquals("nothing shows of a line that may still name one", null to "", read(line.take(12)))
        assertEquals("Drawing a kite" to "It flies.", read("$line\nIt flies."))
        assertEquals("a drawing may say it all", "Drawing a kite" to "", read(line, whole = true))
        assertEquals("a brace of the answer's own is words", null to "{a} and {b}\nare sets", read("{a} and {b}\nare sets"))
        assertTrue("FIRST line" in PhoneCompanion.ASK_INSTRUCTIONS && "do not draw" !in PhoneCompanion.ASK_INSTRUCTIONS)
    }

    @Test fun requestCarriesTheNoteThePassageAndTheQuestion() {
        val span = PhoneCompanion.passage(note, note.indexOf("Why"), note.indexOf("Why"))
        val r = PhoneCompanion.request("Mechanics", note, span, "  ")
        assertTrue(r.startsWith("Note title: Mechanics\nNote text:\n<<<\n# Lagrangians"))
        assertTrue(r.contains("Passage the question is about:\n<<<\nWhy is the sign of V negative here?\n>>>"))
        assertTrue(r.contains("Question: Explain this.\n")) // an empty question explains the passage
        val plain = PhoneCompanion.request("T", "", null, "What is a Lagrangian?")
        assertFalse(plain.contains("Passage")); assertTrue(plain.contains("Question: What is a Lagrangian?"))
    }

    @Test fun aLongNoteIsSentAsAWindowRoundThePassageOnWholeCharacters() {
        val long = "😀".repeat(20_000) + "\nTHE PASSAGE\n" + "é".repeat(30_000)
        val at = long.indexOf("THE PASSAGE")
        val r = PhoneCompanion.request("T", long, PhoneCompanion.Span(at, at + 11), "why")
        assertTrue(r.contains("Note text (part of a longer note):"))
        assertTrue(r.length < PhoneCompanion.MAX_NOTE_CHARS + 400)
        assertTrue(r.contains("\nTHE PASSAGE\n"))
        assertFalse(Regex("[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]").containsMatchIn(r)) // no split emoji
    }

    @Test fun streamReportsWordsAsTheyArriveAndNamesUsageLimits() {
        val seen = ArrayList<String>()
        var clock = 0L
        val stream = ResponseStream(seen::add, everyMs = 50) { clock }
        fun delta(s: String) = stream.event("""{"type":"response.output_text.delta","delta":"$s"}""")
        clock = 100; delta("One ")
        clock = 120; delta("two ") // too soon to show
        clock = 160; delta("three")
        assertEquals(listOf("One ", "One two three"), seen)
        stream.event("""{"type":"response.completed","response":{"status":"completed"}}""")
        assertEquals("One two three", stream.result())
        val limit = assertThrows(IllegalStateException::class.java) {
            ResponseStream().event("""{"type":"response.failed","response":{"error":{"code":"subscription_sharing_usage_limit_exceeded"}}}""")
        }
        assertTrue(limit.message!!.contains("usage limit is reached"))
        assertThrows(IllegalStateException::class.java) { ResponseStream().also { it.event("""{"type":"response.output_text.delta","delta":"x"}""") }.result() }
    }
}
