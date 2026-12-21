package dev.syncr.prototype.companion

import org.junit.Assert.*
import org.junit.Test

/** The sketch request against the real core: its words and its frozen bytes (opt-in -PsyncrNativeHost=true). */
class SketchRequestHostTest {
    private val note = "# Algorithms\n\n## Recursion 😀\n\nSecret far away.\n\nA café example.\n\nThen f(3) calls f(2) and f(1). Déjà.\n\nLast."
    private fun span(words: String) = note.indexOf(words).let { PhoneCompanion.Span(it, it + words.length) }

    @Test fun aSketchSendsTheTitleTheHeadingsAndThePassageOnWholeCharacters() {
        val input = PhoneCompanion.sketchInput("Week 3", note, span("calls f(2)"), " Why? ")
        assertEquals("""Note title (data): Week 3

Section (data): Algorithms > Recursion 😀

Previous paragraph (data):
A café example.

Its paragraph (data):
Then f(3) calls f(2) and f(1). Déjà.

Passage (data):
calls f(2)
User request: Why?""", input)
        assertFalse(input.contains("Secret"))
    }

    @Test fun marksSendTheirClustersAndABlankPassageIsRefusedInThePhonesWords() {
        assertEquals("Note title (data): T\n\nTagged clusters: m1, m3", PhoneCompanion.marksInput("T", "", null, listOf(1, 3), ""))
        val refused = assertThrows(IllegalStateException::class.java) { PhoneCompanion.sketchInput("T", "  ", PhoneCompanion.Span(0, 0), "") }
        assertEquals("Write or select a passage to sketch first.", refused.message)
    }

    @Test fun theFrozenSchemaGoesIntoTheRequestByteForByte() {
        val schema = dev.syncr.core.inkSchema().bytes.decodeToString()
        val body = SubscriptionProtocol.sketchBody("m", dev.syncr.core.inkPrompt().bytes.decodeToString(), schema, "x")
        assertTrue(body.contains(schema))
        org.json.JSONObject(body)
    }
}
