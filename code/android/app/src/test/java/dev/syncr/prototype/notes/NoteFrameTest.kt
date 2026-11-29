package dev.syncr.prototype.notes

import org.junit.Assert.assertEquals
import org.junit.Test

class NoteFrameTest {
    @Test fun sourceLeftAndTopLandAtTheDestinationOrigin() {
        val m = NoteFrame.mappingFor(CanvasRect(400f, 1000f, 1200f, 1600f), 400f)
        assertEquals(0.5f, m.scale, 1e-6f)
        assertEquals(0f to 0f, m.toScreen(400f, 1000f))
    }

    @Test fun sourceRightEdgeLandsAtTheDestinationWidth() {
        val m = NoteFrame.mappingFor(CanvasRect(-200f, 50f, 1400f, 950f), 800f)
        assertEquals(800f, m.toScreen(1400f, 50f).first, 1e-3f)
        assertEquals(0f, m.toScreen(-200f, 50f).first, 1e-3f)
    }

    @Test fun aSourceWithTheDestinationsAspectFillsItsHeightToo() {
        val m = NoteFrame.mappingFor(CanvasRect(100f, 200f, 900f, 800f), 400f)
        assertEquals(300f, m.toScreen(900f, 800f).second, 1e-3f)
    }
}
