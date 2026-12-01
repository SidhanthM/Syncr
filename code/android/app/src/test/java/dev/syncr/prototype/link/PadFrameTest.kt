package dev.syncr.prototype.link

import dev.syncr.core.LinkMessage
import dev.syncr.prototype.tablet.PadRect
import dev.syncr.prototype.tablet.tabletFrameGestureAllowed
import org.junit.Assert.*
import org.junit.Test

/** The pad additions of rework-v1 §V: the pen frame's maths and gesture rule, and a Mac's target message. */
class PadFrameTest {
    private val area = PadRect(100.0, 50.0, 2000.0, 1000.0)
    private val frame = CanvasRect(600.0, 200.0, 1000.0, 500.0)
    private val view = CanvasRect(0.0, 0.0, 3200.0, 2000.0)

    @Test fun macStyleTargetWithWholeNumbersParses() {
        val json = """{"t":"target","note":"N1","sheet":"S1","writable":true,"rev":3,"frame":{"x":650.5,"y":0,"w":1300,"h":634.6},"view":{"x":-598.2,"y":0,"w":3200,"h":2283.5},"page":{"w":4800,"h":2283.5}}"""
        val t = (Messages.parse(byteArrayOf(Wire.KIND_CONTROL.toByte()) + json.toByteArray()) as LinkMessage.Target).info!!
        assertEquals(CanvasRect(650.5, 0.0, 1300.0, 634.6).toWire(), t.frame)
        assertEquals(-598.2, t.view!!.x, 1e-9)
        assertEquals(2283.5, t.pageHeight!!, 1e-9)
    }

    @Test fun penMapsThroughTheFrameAndClampsToIt() {
        assertEquals(Pair(600f, 200f), FrameMapping.toCanvas(area, frame, 100.0, 50.0))
        assertEquals(Pair(1100f, 450f), FrameMapping.toCanvas(area, frame, 1100.0, 550.0))
        assertEquals(Pair(1600f, 700f), FrameMapping.toCanvas(area, frame, 9000.0, 9000.0))
        assertEquals(Pair(600f, 200f), FrameMapping.toCanvas(area, frame, -5.0, -5.0))
    }

    @Test fun onPagesTheFrameNeverGoesPastThePaper() {
        val paper = CanvasRect(0.0, 0.0, 1700.0, 2200.0)
        // Fingers far left: the page follows them, the frame goes right, and stops at the page's right edge (not 4800).
        val pushed = FrameMapping.gesture(area, frame, 1000.0, 500.0, -90000.0, 500.0, 1.0, view, paper = paper)
        assertEquals(1700.0, pushed.right, 1e-9)
        // Pinched as wide as it goes: no wider than the page.
        val wide = FrameMapping.gesture(area, frame, 1100.0, 550.0, 1100.0, 550.0, 0.01, view, paper = paper)
        assertTrue(wide.w <= 1700.0 + 1e-9 && wide.x >= 0.0 && wide.right <= 1700.0 + 1e-9)
        val t = (Messages.parse(byteArrayOf(Wire.KIND_CONTROL.toByte()) +
            """{"t":"target","note":"N1","sheet":"S1","writable":true,"rev":3,"paper":{"x":0,"y":0,"w":1700,"h":2200}}""".toByteArray()) as LinkMessage.Target).info!!
        assertEquals(paper.toWire(), t.paper)
    }

    @Test fun twoFingerDragMovesThePageWithTheFingers() {
        // Fingers move 200 px right and 100 px down: the page follows, so the frame goes left and up by the same in canvas units.
        val moved = FrameMapping.gesture(area, frame, 1000.0, 500.0, 1200.0, 600.0, 1.0, view)
        assertEquals(CanvasRect(500.0, 150.0, 1000.0, 500.0), moved)
        // The canvas point that was under the fingers is still under them.
        assertEquals(FrameMapping.toCanvas(area, frame, 1000.0, 500.0), FrameMapping.toCanvas(area, moved, 1200.0, 600.0))
    }

    @Test fun pinchResizesAroundTheFingersAndStaysInBounds() {
        val closer = FrameMapping.gesture(area, frame, 1100.0, 550.0, 1100.0, 550.0, 2.0, view) // fingers apart: magnify
        assertEquals(500.0, closer.w, 1e-9); assertEquals(250.0, closer.h, 1e-9)
        assertEquals(FrameMapping.toCanvas(area, frame, 1100.0, 550.0), FrameMapping.toCanvas(area, closer, 1100.0, 550.0))
        val wider = FrameMapping.gesture(area, frame, 1100.0, 550.0, 1100.0, 550.0, 0.1, view) // pinched: as large as the view allows
        assertEquals(3200.0, wider.w, 1e-9); assertEquals(1600.0, wider.h, 1e-9)
        assertTrue(wider.x >= 0 && wider.right <= FrameMapping.CANVAS_WIDTH && wider.y >= 0)
        val smallest = FrameMapping.gesture(area, frame, 1100.0, 550.0, 1100.0, 550.0, 100.0, view)
        assertEquals(FrameMapping.MIN_WIDTH, smallest.w, 1e-9)
        // Dragging far right or down never takes the frame off the paper's left or top edge.
        val edge = FrameMapping.gesture(area, frame, 1000.0, 500.0, 90000.0, 90000.0, 1.0, view)
        assertEquals(0.0, edge.x, 1e-9); assertEquals(0.0, edge.y, 1e-9)
        assertEquals(1.0, FrameMapping.gesture(area, frame, 0.0, 0.0, 0.0, 0.0, Double.NaN, null).w / frame.w, 1e-9)
    }

    @Test fun gestureNeedsTwoFingersAFrameAndARestedPen() {
        assertTrue(tabletFrameGestureAllowed(penDown = false, eventTime = 1000, lastPenUp = 600, fingers = 2))
        assertFalse(tabletFrameGestureAllowed(penDown = true, eventTime = 1000, lastPenUp = 0, fingers = 2))
        assertFalse(tabletFrameGestureAllowed(false, eventTime = 1000, lastPenUp = 800, fingers = 2))
        assertFalse(tabletFrameGestureAllowed(false, 1000, 0, fingers = 1))
        assertFalse(tabletFrameGestureAllowed(false, 1000, 0, fingers = 3))
    }

    @Test fun sharedVectorsForPagesAndCanvases() {
        val root = plainJson(java.io.File("../../shared/link-v1/pad-frame-vectors.json").readText())
        fun nums(v: Any?) = (v as List<*>).map { (it as Number).toDouble() }
        val cases = (root["phone_gesture"] as List<*>).map { it as Map<*, *> }
        assertTrue(cases.size >= 4)
        for (c in cases) {
            val a = nums(c["area"]); val st = nums(c["start"]); val f = nums(c["from"]); val t = nums(c["to"]); val vw = nums(c["view"]); val e = nums(c["expect"])
            val got = FrameMapping.gesture(PadRect(a[0], a[1], a[2], a[3]), CanvasRect(st[0], st[1], st[2], st[3]), f[0], f[1], t[0], t[1],
                (c["ratio"] as Number).toDouble(), CanvasRect(vw[0], vw[1], vw[2], vw[3]), unbounded = c["unbounded"] as Boolean)
            assertEquals(c["name"] as String, CanvasRect(e[0], e[1], e[2], e[3]), got)
        }
    }
}
