package dev.syncr.prototype.tablet

import dev.syncr.prototype.notes.CanvasFixtures.line
import dev.syncr.prototype.notes.CanvasFixtures.scene
import dev.syncr.prototype.notes.CanvasFixtures.state
import dev.syncr.prototype.notes.CanvasFixtures.stroke
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * What the pad's Eraser hides while the pen moves (native pad v1 fixes): hit with the notes screen's own eraser rule (the Mac's),
 * hidden until the copy no longer holds the stroke, shown again a bound after pen-up if it still does.
 */
class PadEraseHideTest {
    /** The shown copy holds strokes "a" (x = 50), "b" (x = 50, drawn over a) and "far"; [live] is what its snapshot says is not erased. */
    private class World(val bound: Long = 1_000) {
        val vertical = line(50f to 0f, 50f to 100f)
        val scene = scene(state(listOf(stroke("a"), stroke("b"), stroke("far")), mapOf("a" to vertical, "b" to vertical, "far" to line(500f to 0f, 500f to 100f))))
        var live = setOf("a", "b", "far")
        val hide = PadEraseHide(sweep = { a, b -> scene.strokesSwept(a, b, emptySet()) }, live = { live }, boundMs = bound)
    }

    @Test fun aStrokeAtTheEdgeOfTheEraserReachIsHiddenAndOneJustBeyondIsNot() {
        // Reach is 12 beyond the half-width (2 for a medium pen): 14 from the line, the Mac's own number.
        val edge = World()
        assertTrue(edge.hide.down("note", 36f to 50f))
        assertTrue(edge.hide.hides("a")); assertTrue(edge.hide.hides("b")); assertFalse(edge.hide.hides("far"))
        val beyond = World()
        assertFalse(beyond.hide.down("note", 35f to 50f))
        assertFalse(beyond.hide.hides("a")); assertTrue(beyond.hide.isEmpty)
    }

    @Test fun aSweepHidesWhatTheWholeSegmentTouchesNotJustTheSamples() {
        val w = World()
        assertFalse(w.hide.down("note", 0f to 50f))
        assertTrue(w.hide.move(100f to 50f)) // from one side of the stroke to the other, with no sample near it
        assertTrue(w.hide.hides("a")); assertFalse(w.hide.hides("far"))
    }

    @Test fun aMissHidesNothing() {
        val w = World()
        w.hide.down("note", 200f to 50f)
        assertFalse(w.hide.move(250f to 60f))
        assertTrue(w.hide.isEmpty)
    }

    @Test fun nothingIsHiddenWithoutAGestureAndAMoveBeforeDownDoesNothing() {
        val w = World()
        assertFalse(w.hide.move(50f to 50f))
        w.hide.down("note", 200f to 50f); w.hide.up(0)
        assertFalse(w.hide.move(50f to 50f))
        assertTrue(w.hide.isEmpty)
    }

    @Test fun penUpThenTheCopyWithoutTheStrokeEndsTheHide() {
        val w = World()
        w.hide.down("note", 36f to 50f)
        w.hide.copy() // the copy as it was: still holds both, which the entries now know
        w.hide.up(100)
        assertTrue(w.hide.hides("a"))
        w.live = setOf("far") // the Mac's erase synced
        assertTrue(w.hide.copy())
        assertFalse(w.hide.hides("a")); assertFalse(w.hide.hides("b"))
        assertNull(w.hide.nextExpiry())
    }

    @Test fun aCopyThatStillHoldsTheStrokeKeepsItHiddenUntilTheBound() {
        val w = World(bound = 1_000)
        w.hide.down("note", 36f to 50f)
        w.hide.up(100)
        assertFalse(w.hide.copy()) // some other change synced
        assertTrue(w.hide.hides("a"))
        assertEquals(1_100L, w.hide.nextExpiry())
        assertFalse(w.hide.tick(1_099)); assertTrue(w.hide.hides("a"))
        assertTrue(w.hide.tick(1_100)); assertFalse(w.hide.hides("a")); assertFalse(w.hide.hides("b"))
        assertNull(w.hide.nextExpiry())
    }

    @Test fun ifTheCopyNeverArrivesTheStrokeIsShownAgain() {
        val w = World(bound = 500)
        w.hide.down("note", 36f to 50f)
        w.hide.move(36f to 60f)
        w.hide.up(10_000)
        assertFalse(w.hide.tick(10_499)); assertTrue(w.hide.hides("a"))
        assertTrue(w.hide.tick(10_500)); assertTrue(w.hide.isEmpty)
    }

    @Test fun nothingIsShownAgainWhileThePenIsDown() {
        val w = World(bound = 500)
        w.hide.down("note", 36f to 50f)
        assertFalse(w.hide.tick(1_000_000)); assertTrue(w.hide.hides("a"))
        assertNull(w.hide.nextExpiry())
    }

    @Test fun aNewPassOverAnAlreadyHiddenStrokeKeepsItHiddenWithTheBoundItHas() {
        val w = World(bound = 1_000)
        w.hide.down("note", 36f to 50f); w.hide.up(0)
        assertFalse(w.hide.down("note", 40f to 50f)) // already hidden: nothing new
        assertTrue(w.hide.hides("a"))
        w.hide.up(600)
        assertEquals(1_000L, w.hide.nextExpiry()) // the first pass's bound, not 1_600
        assertTrue(w.hide.tick(1_000)); assertFalse(w.hide.hides("a"))
        // After it was shown again a new pass hides it afresh (and a pass that finds it gone from the copy ends it).
        assertTrue(w.hide.down("note", 40f to 50f)); assertTrue(w.hide.hides("a"))
    }

    @Test fun aNewPassHidesWhatTheFirstMissed() {
        val w = World()
        w.hide.down("note", 36f to 50f); w.hide.up(0)
        assertTrue(w.hide.down("note", 500f to 50f))
        assertTrue(w.hide.hides("a")); assertTrue(w.hide.hides("far"))
    }

    @Test fun aCanceledGesturePutsBackWhatItHidButNotAnEarlierPass() {
        val w = World()
        w.hide.down("note", 500f to 50f); w.hide.up(0) // first pass hid "far"
        w.hide.down("note", 36f to 50f)
        assertTrue(w.hide.hides("a"))
        assertTrue(w.hide.cancel())
        assertFalse(w.hide.hides("a")); assertTrue(w.hide.hides("far"))
        assertFalse(w.hide.move(36f to 60f)) // the gesture is over
    }

    @Test fun aChangeOfNoteClearsEverything() {
        val w = World()
        w.hide.down("note", 36f to 50f); w.hide.up(0)
        assertFalse(w.hide.noteChanged("note"))
        assertTrue(w.hide.hides("a"))
        assertTrue(w.hide.noteChanged("other"))
        assertTrue(w.hide.isEmpty)
        assertNull(w.hide.nextExpiry())
        assertFalse(w.hide.noteChanged(null)) // nothing left to clear
    }

    @Test fun aGestureOnAnotherNoteClearsWhatTheLastOneHid() {
        val w = World()
        w.hide.down("note", 36f to 50f); w.hide.up(0)
        w.hide.down("other", 500f to 50f)
        assertFalse(w.hide.hides("a")); assertTrue(w.hide.hides("far"))
    }

    @Test fun aStrokeTheCopyDidNotHoldWhenHitIsHiddenUntilTheCopyHoldsItAndThenDropsIt() {
        // The pen's own kept stroke, not in the copy yet: the Mac erases it, the copy gets it live (or already erased) a moment later.
        val w = World()
        w.live = setOf("far")
        w.hide.down("note", 36f to 50f); w.hide.up(0)
        assertTrue(w.hide.hides("a"))
        assertFalse(w.hide.copy()) // not in the copy yet: still hidden
        w.live = setOf("a", "b", "far") // the copy holds it as the pad hands the stroke over
        assertFalse(w.hide.copy()); assertTrue(w.hide.hides("a"))
        w.live = setOf("far") // then the erase
        assertTrue(w.hide.copy()); assertFalse(w.hide.hides("a"))
    }
}
