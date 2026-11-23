package dev.syncr.prototype.link

import dev.syncr.core.PadPath
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PadPathsTest {
    private var now = 1_000L
    private val sent = ArrayList<PadPath>()
    private val paths = PadPaths({ sent += it }, { now }, tapSlop = 8f)

    private fun begin(kind: String, x: Float = 100f, y: Float = 200f) = paths.begin(kind, "n", "s", "canvas", null, x, y)

    @Test fun eraseGoesLiveInBatchesAndEndsWithTheLastPoints() {
        begin("erase")
        assertEquals(listOf("begin"), sent.map { it.phase })
        assertEquals(listOf(100.0, 200.0), sent[0].pts)
        paths.add(110f, 210f); paths.flush()                 // inside the batch window: held
        assertEquals(1, sent.size)
        now += 16
        paths.add(120f, 220f); paths.flush()
        assertEquals(listOf("begin", "move"), sent.map { it.phase })
        assertEquals(listOf(110.0, 210.0, 120.0, 220.0), sent[1].pts)
        paths.add(130f, 230f); paths.end()
        assertEquals(listOf("begin", "move", "end"), sent.map { it.phase })
        assertEquals(listOf(130.0, 230.0), sent[2].pts)
        assertEquals(1, sent.map { it.id }.toSet().size)
        assertFalse(paths.active)
    }

    @Test fun aTapWithTheLassoOrTypingIsOneMessageWithOnePoint() {
        for (kind in listOf("select", "tap")) {
            sent.clear()
            begin(kind); paths.add(102f, 201f); paths.flush(force = true); paths.end()
            assertEquals(1, sent.size)
            assertEquals("tap", sent[0].kind); assertEquals("end", sent[0].phase); assertEquals(listOf(100.0, 200.0), sent[0].pts)
        }
    }

    @Test fun aLassoDragIsHeldUntilThePenLeavesTheSlopThenCarriesEverything() {
        begin("select")
        paths.add(103f, 201f); paths.flush()
        assertTrue(sent.isEmpty())
        paths.add(150f, 260f); paths.flush()
        assertEquals("select", sent.single().kind); assertEquals("begin", sent.single().phase)
        assertEquals(listOf(100.0, 200.0, 103.0, 201.0, 150.0, 260.0), sent.single().pts)
        paths.end()
        assertEquals("end", sent.last().phase)
    }

    @Test fun aFastDragThatEndsBeforeAnyFlushStillSendsBeginThenEnd() {
        begin("select"); paths.add(300f, 400f); paths.end()
        assertEquals(listOf("begin", "end"), sent.map { it.phase })
    }

    @Test fun typingNeverSendsADrag() {
        begin("tap"); paths.add(300f, 400f); paths.flush(true); paths.end()
        assertTrue(sent.isEmpty())
    }

    @Test fun cancelTellsTheMacOnlyWhenItHeardOfTheGesture() {
        begin("select"); paths.cancel()
        assertTrue(sent.isEmpty())
        begin("erase"); paths.add(1f, 2f); paths.cancel()
        assertEquals(listOf("begin", "cancel"), sent.map { it.phase })
        assertTrue(sent.last().pts.isEmpty())
        paths.add(5f, 5f); paths.end()
        assertEquals(2, sent.size) // nothing after a cancel
    }

    @Test fun aSecondGestureCancelsTheFirstAndPointsAreRounded() {
        begin("erase"); begin("erase", 0.123456f, 9.999f)
        assertEquals(listOf("begin", "cancel", "begin"), sent.map { it.phase })
        assertEquals(listOf(0.12, 10.0), sent.last().pts)
        assertTrue(sent.map { it.id }.distinct().size == 2)
    }

    @Test fun aLongWaitIsSplitInMessagesTheParserTakes() {
        begin("erase")
        repeat(5000) { paths.add(it.toFloat(), 1f) }
        paths.end()
        assertTrue(sent.all { it.pts.size <= PadPaths.MAX_NUMBERS })
        assertEquals("end", sent.last().phase)
        assertEquals(10_002, sent.sumOf { it.pts.size })
    }
}
