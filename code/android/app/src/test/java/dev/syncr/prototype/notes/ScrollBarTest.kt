package dev.syncr.prototype.notes

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ScrollBarTest {
    private fun thumb(range: Float, ty: Float = 0f) = scrollThumb(range, viewHeight = 1000, trackTop = 100f, trackBottom = 900f, ty = ty, minLength = 36f)

    @Test fun hiddenWhileTheContentFitsTheView() {
        assertNull(thumb(0f))
        assertNull(thumb(1000f))
    }

    @Test fun lengthIsTheVisibleShareAndPositionHowFarDown() {
        assertEquals(200f, thumb(3000f)!!.length, 0.01f) // 1000 of 4000, of an 800 track
        assertEquals(100f, thumb(3000f)!!.top, 0.01f)
        assertEquals(400f, thumb(3000f, ty = -1500f)!!.top, 0.01f)
        assertEquals(700f, thumb(3000f, ty = -3000f)!!.top, 0.01f)
        assertEquals(36f, thumb(1_000_000f)!!.length, 0.01f)
    }

    @Test fun draggingIsTheInverseOfThePlace() {
        val t = thumb(3000f)!!
        assertEquals(-1500f, t.tyFor(400f), 0.01f)
        assertEquals(0f, t.tyFor(-50f), 0.01f)
        assertEquals(-3000f, t.tyFor(5000f), 0.01f)
    }

    @Test fun onlyTheBarAtTheRightEdgeIsHit() {
        val t = thumb(3000f)!!
        assertTrue(t.hit(1060f, 150f, width = 1080, target = 72f))
        assertFalse(t.hit(1000f, 150f, width = 1080, target = 72f))
        assertFalse(t.hit(1060f, 500f, width = 1080, target = 72f))
    }

    @Test fun theNoteWakesItOnlyWhenTheViewMovesAndItSettlesAfterASecond() {
        val wake = ScrollWake()
        assertFalse(wake.see(0f, 1f, now = 0)) // opened at the top
        assertFalse(wake.open(0))
        assertTrue(wake.see(-10f, 1f, now = 100))
        assertTrue(wake.open(1099))
        assertFalse(wake.open(1100))
        assertFalse(wake.see(-10f, 1f, now = 2000)) // a redraw, or a sideways pan
        assertTrue(wake.see(-10f, 2f, now = 3000)) // zoom alone
    }

    @Test fun reopeningAwayFromTheTopWakesIt() {
        val wake = ScrollWake().apply { see(-10f, 1f, 0); reset() }
        assertTrue(wake.see(-500f, 1f, now = 5000))
    }

    @Test fun heldStaysOpenAndSettlesASecondAfterTheLift() {
        val wake = ScrollWake()
        wake.hold()
        assertTrue(wake.open(60_000))
        wake.release(60_000)
        assertTrue(wake.open(60_999))
        assertFalse(wake.open(61_000))
    }
}
