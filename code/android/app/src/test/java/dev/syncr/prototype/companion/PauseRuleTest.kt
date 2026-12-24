package dev.syncr.prototype.companion

import dev.syncr.core.Began
import dev.syncr.core.CompanionMode
import dev.syncr.core.SampleChannels
import java.io.File
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class PauseRuleTest {
    private val shared = JSONObject(File("../../shared/companion/pause-v1.json").readText())
    private fun began(name: String) = when (name) { "question" -> Began.QUESTION; "sum" -> Began.SUM; "noticed" -> Began.NOTICED; else -> error(name) }

    @Test fun theSharedCasesHoldOnThePhone() {
        val cases = shared.getJSONArray("cases")
        assertTrue(cases.length() > 0)
        for (i in 0 until cases.length()) {
            val case = cases.getJSONObject(i); val m = case.getJSONObject("moment")
            val moment = PauseRule.Moment(m.getDouble("still"), if (m.has("sinceRead") && !m.isNull("sinceRead")) m.getDouble("sinceRead") else null,
                m.getInt("nothingToSay"), PauseRule.Sign.valueOf(m.getString("sign").uppercase()), m.getInt("strokes"), m.getInt("letters"),
                m.getBoolean("busy"), m.getBoolean("unopened"), m.getBoolean("shareUsed"))
            assertEquals(case.getString("name"), if (case.isNull("due")) null else began(case.getString("due")), PauseRule.due(moment))
        }
        val counts = shared.getJSONArray("nothingToSay")
        for (i in 0 until counts.length()) counts.getJSONObject(i).let {
            assertEquals(it.getInt("then"), PauseRule.nothingToSay(it.getInt("count"), began(it.getString("began")), it.getBoolean("spoke")))
        }
    }

    @Test fun theDaysShareIsTheMacs() {
        var meter = Meter("2026-12-24", tokenLimit = 1_000, requestLimit = 10)
        // Counted as soon as it goes out: a cancelled request stays counted.
        repeat(5) { meter = meter.sent(byItself = true) }
        assertTrue(meter.reached(byItself = true))
        assertFalse(meter.reached(byItself = false))
        assertFalse(meter.copy(unlimited = true).reached(byItself = true))
        meter = Meter("2026-12-24", tokenLimit = 1_000, requestLimit = 10).sent(true).metered(500, true)
        assertEquals(0, meter.unmetered)
        assertTrue(meter.reached(byItself = true))
        assertFalse(meter.reached)
        meter = meter.sent(false).metered(500, false)
        assertTrue(meter.reached)
        assertEquals(Meter("2026-12-25", tokenLimit = 1_000, requestLimit = 10), meter.on("2026-12-25"))
        assertEquals(40 to 0, Meter("d").answers())
    }

    @Test fun theCostComesFromTheLastEvent() {
        var cost = 0
        val stream = ResponseStream(onCost = { cost = it })
        stream.event("""{"type":"response.output_text.delta","delta":"Hi."}""")
        stream.event("""{"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":30,"output_tokens":12,"total_tokens":42}}}""")
        assertEquals("Hi.", stream.result())
        assertEquals(42, cost)
    }

    @Test fun typingCountsItsLettersAndItsLastSign() {
        val written = Written()
        written.typed("Calls form a tree.", "Calls form a tree. Why two ?", 10.0)
        assertEquals(7, written.letters)
        assertEquals(PauseRule.Sign.QUESTION, written.sign { error("typed, so the core is not asked") })
        assertEquals(28, written.place)
        written.typed("Calls form a tree. Why two ?", "Calls form a tree. Why two ? So 3+4=", 11.0)
        assertEquals(PauseRule.Sign.EQUALS, written.sign { null })
        written.typed("Calls form a tree. Why two ? So 3+4=", "Calls form a tree. Why two ? So 3+4", 12.0)
        assertEquals(PauseRule.Sign.NONE, written.sign { null })
        written.read()
        assertFalse(written.anything)
    }

    @Test fun nothingIsReadUnlessThePauseMaySpend() {
        val written = Written().apply { typed("", "Why?", 0.0) }
        fun due(mode: CompanionMode = CompanionMode.THINKS_WITH_YOU, on: Written = written, busy: Boolean = false, shareUsed: Boolean = false) =
            ReadAlong.due(mode, on, 10.0, null, busy, emptyList(), shareUsed) { null }
        assertEquals(Began.QUESTION, due())
        assertNull(due(CompanionMode.WHEN_ASKED))
        assertNull(due(CompanionMode.OFF))
        assertNull(due(busy = true)) // offline, or the pen down or near
        assertNull(due(shareUsed = true))
        assertNull(due(on = Written())) // a note only looked at
        // What goes through every item of the note is not asked unless the rule says yes without it.
        assertNull(ReadAlong.due(CompanionMode.THINKS_WITH_YOU, written, 1.0, null, false, emptyList(), false, held = { error("asked") }) { null })
    }

    @Test fun onePauseMakesTwoRequestsAtMost() = runBlocking {
        suspend fun requests(says: String, stale: Boolean = false): Pair<List<String>, ReadAlong.Look> {
            val asked = mutableListOf<String>()
            val look = ReadAlong.look("Title", "Why two?", PhoneCompanion.Span(0, 8), null, "cheap", "good",
                ask = { model, _, _, _ -> asked += model; if (model == "cheap") says else "Because." }, stale = { stale }, speaking = {})
            return asked to look
        }
        val speak = """{"decision":"speak","reason":"r","kind":"picture"}"""
        requests(speak).let { (asked, look) -> assertEquals(listOf("cheap", "good"), asked); assertEquals("Because.", look.words) }
        requests("""{"decision":"quiet","reason":"r","kind":"question"}""").let { (asked, look) -> assertEquals(listOf("cheap"), asked); assertFalse(look.spoke) }
        requests(speak, stale = true).let { (asked, look) -> assertEquals(listOf("cheap"), asked); assertNull(look.words) }
    }

    @Test fun noMoreStrokesAreKeptThanOneReadCanUse() {
        val written = Written()
        fun stroke(samples: Int) = SampleChannels(List(samples) { 1f }, List(samples) { 1f }, List(samples) { 1f }, List(samples) { 0u }, null, null)
        repeat(400) { written.stroke("s", stroke(2), it.toDouble()) }
        assertEquals(300, written.strokes.size)
        written.stroke("s", stroke(29_999), 500.0)
        assertEquals(1, written.strokes.size)
        written.read()
        written.stroke("s", stroke(2), 501.0)
        assertEquals(1, written.strokes.size)
    }

    @Test fun onlyAPlainSpeakIsAnswered() {
        assertEquals("explanation", ReadAlong.speaks("""{"decision":"speak","reason":"r","kind":"explanation"}\n"""))
        for (quiet in listOf("""{"decision":"quiet","reason":"r","kind":"question"}""", """{"decision":"speak","reason":"r","kind":"song"}""",
            "Sure! I would say speak.", "")) assertNull(quiet, ReadAlong.speaks(quiet))
        assertEquals("gpt-6-luna", ReadAlong.cheapest(listOf("gpt-6-sol", "gpt-6-luna", "gpt-6-terra")))
        assertEquals("only", ReadAlong.cheapest(listOf("only")))
        val long = "a".repeat(5_000)
        assertTrue(ReadAlong.gateInput(long, null).length < 2_600)
        assertTrue(ReadAlong.gateInput(long, PhoneCompanion.Span(1_000, 4_000)).length < 4_200)
    }
}
