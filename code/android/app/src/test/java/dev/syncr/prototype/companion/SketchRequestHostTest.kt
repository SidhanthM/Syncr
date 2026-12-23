package dev.syncr.prototype.companion

import dev.syncr.core.SketchRect
import dev.syncr.core.StrokeCluster
import dev.syncr.prototype.notes.SketchTarget
import org.junit.Assert.*
import org.junit.Test

/** The sketch request against the real core: its words and its body (opt-in -PsyncrNativeHost=true). */
class SketchRequestHostTest {
    private val note = "# Algorithms\n\n## Recursion 😀\n\nSecret far away.\n\nA café example.\n\nThen f(3) calls f(2) and f(1). Déjà.\n\nLast."
    private val under = SketchTarget("n", "s", "b", "", 0, 0u, 100f, 1400f, 340f)
    private fun span(words: String) = note.indexOf(words).let { PhoneCompanion.Span(it, it + words.length) }

    @Test fun aSketchSendsTheTitleTheHeadingsAndThePassageOnWholeCharacters() {
        val input = PhoneCompanion.sketchInput("Week 3", note, span("calls f(2)"), " Why? ", under.request())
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

    @Test fun marksSendWhereTheirClustersAreAndABlankPassageIsRefusedInThePhonesWords() {
        val clusters = listOf(1u, 3u).map { StrokeCluster(it, SketchRect(100f * it.toInt(), 600f, 60f, 90f), SketchRect(100f * it.toInt(), 600f, 30f, 30f), emptyList()) }
        val input = PhoneCompanion.sketchInput("T", "", null, "", under.request().copy(clusters = clusters))
        assertTrue(input, input.startsWith("Note title (data): T\n\nMarks (width by height at x,y): 1: 60 by 90 at "))
        assertTrue(input, "; 3: 60 by 90 at " in input)
        val refused = assertThrows(IllegalStateException::class.java) {
            PhoneCompanion.sketchInput("T", "  ", PhoneCompanion.Span(0, 0), "", under.request())
        }
        assertEquals("Write or select a passage to sketch first.", refused.message)
    }

    @Test fun thePromptGoesInAsTheDeveloperMessageWithNoSchema() {
        val prompt = dev.syncr.core.inkPrompt()
        val body = org.json.JSONObject(SubscriptionProtocol.sketchBody("m", prompt, "x"))
        assertFalse(body.has("text"))
        assertEquals(prompt, body.getJSONArray("input").getJSONObject(0).getString("content"))
    }
}
