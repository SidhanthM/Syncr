package dev.syncr.prototype.tablet

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/**
 * The pad pen's own stroke is never missing and never doubled (native pad v1 N.2): in every order of pen-up, the wet layer letting
 * go, the copy arriving, a refusal and the session ending, for one stroke and two in flight, each stroke is drawn by exactly one of
 * the pad and the copy, until it is refused, expired or its session ended (then by neither).
 */
class PadInkHandoverTest {
    /** The world the pad sees: the handover, the IDs the shown copy holds, and strokes that left on purpose. */
    private class World {
        val h = PadInkHandover<String>(boundMs = 1_000, cap = 3)
        val copy = mutableSetOf<String>()
        val started = mutableSetOf<String>()
        val leftOnPurpose = mutableSetOf<String>()
        var now = 0L

        fun down(id: String) { h.down(id, NOTE); started += id }
        fun up(id: String) = h.up(id, "ink-$id", now)
        fun handedOver(id: String) = h.handedOver(id)
        fun inCopy(id: String) { copy += id; h.copy(copy) }
        fun refused(id: String) { h.refused(id); leftOnPurpose += id }
        fun endSession() { h.endSession(); started.filter { h.stage(it) != PadInkHandover.Stage.WET }.forEach { leftOnPurpose += it } }

        fun check(where: String) {
            for (id in started) {
                val pad = h.padDraws(id)
                val fromCopy = id in copy && !h.hidesCopy(id)
                if (pad && fromCopy) fail("$where: $id drawn twice")
                if (!pad && !fromCopy && id !in leftOnPurpose) fail("$where: $id missing")
            }
        }
    }

    private class Step(val name: String, val after: List<String>, val run: World.() -> Unit)

    /** Runs every order of [steps] that respects each step's [Step.after], checking after each step. Returns how many orders ran. */
    private fun everyOrder(steps: List<Step>, end: World.() -> Unit = {}): Int {
        var orders = 0
        fun go(done: List<Step>, world: () -> World) {
            val left = steps.filter { it !in done }
            if (left.isEmpty()) {
                val w = world()
                w.end()
                orders++
                return
            }
            for (s in left) {
                if (!s.after.all { a -> done.any { it.name == a } }) continue
                val next = done + s
                go(next) {
                    val w = world()
                    s.run(w)
                    w.check(next.joinToString(" > ") { it.name })
                    w
                }
            }
        }
        go(emptyList()) { World() }
        return orders
    }

    private fun stroke(id: String, after: List<String> = emptyList()) = listOf(
        Step("down $id", after) { down(id) },
        Step("up $id", listOf("down $id")) { up(id) },
        Step("handover $id", listOf("up $id")) { handedOver(id) },
    )

    @Test fun oneStrokeEveryOrderOfPenUpWetLayerAndCopy() {
        val n = everyOrder(stroke("A") + Step("copy A", listOf("up A")) { inCopy("A") }) {
            assertFalse("in the copy: the pad lets it go", h.padDraws("A"))
            assertFalse(h.hidesCopy("A"))
        }
        assertEquals("pen-up then the copy before, at or after the wet layer lets go", 2, n)
    }

    @Test fun twoStrokesInFlightEveryOrder() {
        // B is drawn after A's pen-up (one pen); either copy may arrive at any time after its stroke's pen-up.
        val steps = stroke("A") + stroke("B", after = listOf("up A")) +
            Step("copy A", listOf("up A")) { inCopy("A") } + Step("copy B", listOf("up B")) { inCopy("B") }
        val n = everyOrder(steps) {
            assertTrue(kept(this).isEmpty())
            assertFalse(h.padDraws("A") || h.padDraws("B"))
        }
        assertTrue("many orders ran: $n", n > 50)
    }

    @Test fun aCopyArrivingMidStrokeForAnEarlierStrokeTakesOnlyThatOne() {
        val w = World()
        w.down("A"); w.up("A"); w.handedOver("A")
        w.down("B")
        w.check("B under the pen, A kept")
        w.inCopy("A")
        w.check("copy holds A")
        assertFalse(w.h.padDraws("A"))
        assertEquals(PadInkHandover.Stage.WET, w.h.stage("B"))
        assertFalse("the copy has no B to hide", w.h.hidesCopy("A"))
        w.up("B"); w.handedOver("B")
        assertEquals(listOf("ink-B"), kept(w))
        w.check("B kept")
    }

    @Test fun refusalInEveryOrder() {
        val steps = stroke("A") + stroke("B", after = listOf("up A")) +
            Step("refuse A", listOf("up A")) { refused("A") } + Step("copy B", listOf("up B")) { inCopy("B") }
        everyOrder(steps) {
            assertFalse("refused: gone", h.padDraws("A"))
            assertFalse(h.padDraws("B"))
        }
    }

    @Test fun sessionEndInEveryOrder() {
        // The session can end at any point after A's pen-up; B may be under the pen then and is not touched.
        val steps = stroke("A") + stroke("B", after = listOf("up A")) + Step("session ends", listOf("up A")) { endSession() }
        everyOrder(steps) {
            assertFalse("A was finished when the session ended", h.padDraws("A"))
        }
    }

    @Test fun aRefusedStrokeOnTheWetLayerGoesWhenTheLayerLetsGo() {
        val w = World()
        w.down("A"); w.up("A")
        w.refused("A")
        assertTrue("still on the wet layer this frame", w.h.padDraws("A"))
        assertFalse(w.handedOver("A"))
        assertFalse(w.h.padDraws("A"))
        assertTrue(kept(w).isEmpty())
    }

    @Test fun theCopyArrivingBeforeTheWetLayerLetsGoIsHiddenThenShown() {
        val w = World()
        w.down("A"); w.up("A")
        w.inCopy("A")
        assertTrue("the wet layer draws it; the copy's is hidden", w.h.hidesCopy("A"))
        assertFalse("not kept: the copy has it", w.handedOver("A"))
        assertFalse(w.h.hidesCopy("A"))
        assertTrue(kept(w).isEmpty())
    }

    @Test fun cancelLeavesAtOnceAndNeverWaitsForTheCopy() {
        val w = World()
        w.down("A")
        w.h.cancel("A")
        assertFalse(w.h.padDraws("A"))
        assertNull(w.h.stage("A"))
    }

    @Test fun keptStrokesAreTheShownNotesOnly() {
        val h = PadInkHandover<String>()
        h.down("A", "n1"); h.up("A", "a", 0); h.handedOver("A")
        h.down("B", "n2"); h.up("B", "b", 0); h.handedOver("B")
        assertEquals(listOf("a"), h.kept("n1"))
        assertEquals(listOf("b"), h.kept("n2"))
        assertTrue(h.kept(null).isEmpty())
    }

    @Test fun theBoundRunsOnlyWhileConnectedAndRestartsWhenTheLinkChanges() {
        val h = PadInkHandover<String>(boundMs = 1_000)
        h.down("A", NOTE); h.up("A", "a", 0); h.handedOver("A")
        assertEquals(1_000L, h.nextExpiry())
        assertFalse(h.tick(999))
        h.linkChanged(false, 500)
        assertNull("nothing expires while the link is down", h.nextExpiry())
        assertFalse(h.tick(5_000))
        assertTrue(h.padDraws("A"))
        h.linkChanged(true, 6_000)
        assertEquals("the clock starts again when the link returns", 7_000L, h.nextExpiry())
        assertFalse(h.tick(6_999))
        assertTrue(h.tick(7_000))
        assertFalse(h.padDraws("A"))
        assertNull(h.nextExpiry())
    }

    @Test fun theBoundNeverTouchesAStrokeStillOnTheWetLayer() {
        val h = PadInkHandover<String>(boundMs = 1_000)
        h.down("A", NOTE)
        assertFalse(h.tick(10_000))
        h.up("A", "a", 10_000)
        assertFalse(h.tick(20_000))
        assertTrue(h.padDraws("A"))
        assertTrue("kept on handover, with its pen-up clock", h.handedOver("A"))
        assertTrue(h.tick(20_000))
    }

    @Test fun theOldestKeptStrokeGoesPastTheCap() {
        val w = World() // cap 3
        for (id in listOf("A", "B", "C", "D")) { w.down(id); w.up(id); w.handedOver(id) }
        assertEquals(listOf("ink-B", "ink-C", "ink-D"), kept(w))
        assertFalse(w.h.padDraws("A"))
    }

    @Test fun anErasedStrokeInTheCopyStillCountsAsTheCopys() {
        // The copy's IDs include erased strokes (the Mac erased it before the copy came): the pad must not keep drawing it.
        val w = World()
        w.down("A"); w.up("A"); w.handedOver("A")
        w.inCopy("A")
        assertFalse(w.h.padDraws("A"))
    }

    private fun kept(w: World) = w.h.kept(NOTE)

    private companion object {
        const val NOTE = "note"
    }
}
