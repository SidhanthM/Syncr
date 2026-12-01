package dev.syncr.prototype.tablet

import org.junit.Assert.assertEquals
import org.junit.Test

class TabletMappingTest {
    private val pad = PadRect(0.0, 0.0, 3000.0, 1400.0)

    @Test fun activeAreaIsTheLargestCentredRectangleOfTheViewsShape() {
        val a = TabletMapper(pad, 4800.0, 3000.0).activeArea
        assertEquals(1400.0, a.height, 1e-9)
        assertEquals(1400.0 * 4800 / 3000, a.width, 1e-9)
        assertEquals((3000.0 - a.width) / 2, a.left, 1e-9)
        assertEquals(0.0, a.top, 1e-9)
    }

    @Test fun startAlignedAreaHugsTheLeftAndLeavesTheSpareWidthOnTheRight() {
        val a = TabletMapper(PadRect(10.0, 0.0, 3000.0, 1400.0), 4800.0, 3000.0, startAligned = true).activeArea
        assertEquals(10.0, a.left, 1e-9)
        assertEquals(1400.0, a.height, 1e-9)
        assertEquals(1400.0 * 4800 / 3000, a.width, 1e-9)
    }

    @Test fun portraitPadKeepsOneScaleForBothAxes() {
        val a = TabletMapper(PadRect(0.0, 0.0, 1000.0, 2300.0), 4800.0, 3000.0).activeArea
        assertEquals(1000.0, a.width, 1e-9)
        assertEquals(1000.0 * 3000 / 4800, a.height, 1e-9)
    }

    @Test fun captionsNameWifiStream() {
        assertEquals("Sid's MacBook Air · Stream · Wi-Fi", LinkStatus.padCaption("Sid's MacBook Air", null))
        assertEquals("Not connected · Stream · Wi-Fi", LinkStatus.padCaption(null, null))
        assertEquals("Mac is off · Stream · Wi-Fi", LinkStatus.padCaption("Mac", "Mac is off"))
        assertEquals("Tablet mode pad. Stream over Wi-Fi. Writing into the note open on Mac. Whole note view.", LinkStatus.caption("Mac", null))
    }
}
