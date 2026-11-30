package dev.syncr.prototype.notes

import dev.syncr.core.PageFlip
import dev.syncr.core.PullAxis
import dev.syncr.core.PullInput
import dev.syncr.core.flipDecision
import dev.syncr.core.pullThresholds
import org.junit.Assert.*
import org.junit.Test

/** The pull past the end, moved out of the note view: what it decides from the core's numbers (the numbers are the shared vectors'). */
class PagePullHostTest {
    private var measured = 0
    private val numbers = pullThresholds(1080f, 100f, PullInput.TOUCH, 2.75f)
    private val pull = PagePull { measured++; numbers }
    private val m = SheetMapping(.5f, 10f, -40f)

    @Test fun theNumbersAreTakenOncePerFingerAndAgainAfterAResize() {
        pull.arm(false, 0f, 1f); pull.arm(false, 0f, 2f); pull.hint(false, 0f, 3f, false)
        assertEquals(1, measured)
        pull.fingerDown(); pull.rules
        assertEquals(2, measured)
        pull.forgetNumbers(); pull.rules; pull.rules
        assertEquals(3, measured)
    }

    @Test fun armingTicksOnceOnTheMoveThatCrossesAndAgainAfterFallingBack() {
        val down = numbers.verticalAdd
        assertFalse(pull.arm(false, 0f, down - 1f))
        assertTrue(pull.arm(false, 0f, down))
        assertFalse(pull.arm(false, 0f, down + 50f))
        assertFalse(pull.arm(false, 0f, down - 1f))
        assertTrue(pull.arm(false, 0f, down + 1f))
        // Paginated: either way sideways, by the flip number; a new finger starts unarmed.
        pull.fingerDown()
        assertTrue(pull.arm(true, -numbers.flip, 0f))
        assertFalse(pull.arm(true, numbers.flip, 0f))
        pull.fingerDown()
        assertTrue(pull.arm(true, numbers.flip, 0f))
    }

    @Test fun lettingGoActsAsTheCoreDecides() {
        assertEquals(PagePull.Lift.UNUSED, pull.lift(false, 30f, 0f, 0f, 0, false))
        assertEquals(PagePull.Lift.UNUSED, pull.lift(true, 0f, 30f, 0f, 0, false))
        assertEquals(PagePull.Lift.ADD, pull.lift(false, 0f, numbers.verticalAdd, 0f, 0, false))
        assertEquals(PagePull.Lift.SPRING, pull.lift(false, 0f, 1f, 0f, 0, false))
        val expected = mapOf(PageFlip.NEXT to PagePull.Lift.NEXT, PageFlip.PREVIOUS to PagePull.Lift.PREVIOUS,
            PageFlip.ADD to PagePull.Lift.ADD, PageFlip.STAY to PagePull.Lift.SPRING)
        val seen = mutableSetOf<PageFlip>()
        pull.moved(1_000)
        for (px in listOf(-3f * numbers.flip, -numbers.flip, -1f, 1f, numbers.flip, numbers.add, 3f * numbers.add))
            for (vx in listOf(-4_000f, 0f, 4_000f)) for (now in listOf(1_000L, 1_500L)) for (last in listOf(false, true)) {
                // The pull's age is from the last pan, and a finger moving left (negative vx) is a positive velocity for the core.
                val core = flipDecision(numbers, PullAxis.HORIZONTAL, px, -vx, now - 1_000, last)
                seen += core
                assertEquals(expected.getValue(core), pull.lift(true, px, 0f, vx, now, last))
            }
        assertEquals(PageFlip.entries.toSet(), seen)
    }

    @Test fun theStretchMovesWhatIsDrawnWithinItsCaps() {
        assertSame(m, pull.stretched(m, false, 0f, 0f))
        assertSame(m, pull.stretched(m, false, 0f, -5f))
        assertSame(m, pull.stretched(m, false, 40f, 0f)) // sideways means nothing while scrolling
        val down = pull.stretched(m, false, 0f, 40f)
        assertEquals(SheetMapping(m.scale, m.tx, m.ty - (40f * pageRules.resist).coerceIn(0f, pageRules.maxStretch)), down)
        assertEquals(m.ty - pageRules.maxStretch, pull.stretched(m, false, 0f, 1e6f).ty)
        assertSame(m, pull.stretched(m, true, 0f, 40f)) // and down means nothing while flipping
        assertEquals(SheetMapping(m.scale, m.tx - 30f * pageRules.resist, m.ty), pull.stretched(m, true, 30f, 0f))
        assertEquals(m.tx + numbers.stretchCap, pull.stretched(m, true, -1e6f, 0f).tx)
        assertEquals(m.tx - numbers.stretchCap, pull.stretched(m, true, 1e6f, 0f).tx)
    }

    @Test fun theHintShowsOnlyWhereLettingGoCanAddAPage() {
        assertNull(pull.hint(false, 0f, 0f, false))
        assertEquals(false, pull.hint(false, 0f, numbers.verticalAdd - 1f, false))
        assertEquals(true, pull.hint(false, 0f, numbers.verticalAdd, false))
        assertNull(pull.hint(true, numbers.add, 0f, false)) // not the last row: a flip, not an added page
        assertNull(pull.hint(true, -numbers.add, 0f, true))
        assertEquals(false, pull.hint(true, numbers.add - 1f, 0f, true))
        assertEquals(true, pull.hint(true, numbers.add, 0f, true))
    }
}
