package dev.syncr.prototype.notes

import android.content.Context
import android.view.InputDevice
import android.view.MotionEvent
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import dev.syncr.core.*
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class StylusInputTest {
    private data class Pointer(val id: Int, val tool: Int, val x: Float, val y: Float)
    // y = 400 lies inside the continuous canvas.
    private fun finger(id: Int = 7, x: Float = 100f, y: Float = 400f) = Pointer(id, MotionEvent.TOOL_TYPE_FINGER, x, y)
    private fun pen(id: Int = 42, x: Float = 100f, y: Float = 400f) = Pointer(id, MotionEvent.TOOL_TYPE_STYLUS, x, y)
    private fun event(action: Int, time: Long, vararg pointers: Pointer): MotionEvent = MotionEvent.obtain(
        100L, time, action, pointers.size,
        pointers.map { p -> MotionEvent.PointerProperties().apply { id = p.id; toolType = p.tool } }.toTypedArray(),
        pointers.map { p -> MotionEvent.PointerCoords().apply { x = p.x; y = p.y; pressure = .7f; size = .1f } }.toTypedArray(),
        0, 0, 1f, 1f, 0, 0, InputDevice.SOURCE_STYLUS, 0)
    private fun send(view: NoteCanvasView, action: Int, time: Long, vararg pointers: Pointer) {
        event(action, time, *pointers).useEvent { view.onTouchEvent(it) }
    }
    private fun MotionEvent.useEvent(block: (MotionEvent) -> Unit) { try { block(this) } finally { recycle() } }
    private fun paper(): NoteCanvasView {
        val context = ApplicationProvider.getApplicationContext<Context>()
        return NoteCanvasView(context).apply {
            layout(0, 0, 1600, 1000)
            update(NotesState(snapshot = NoteSnapshot("note", "Test", null,
                EntityHead("create", null), listOf(SheetView("sheet", "create")), emptyList(), 1u,
                EventCursor("stream", 1u), null, null, emptyList(), emptyList(), kind = NoteKind.NOTE)), false)
        }
    }
    private fun pageX(view: NoteCanvasView, screenX: Float) = view.viewport.mapping!!.toSheet(screenX, 400f).first
    @Test fun fingersNeverInkAndStableStylusIdWinsOverPalmNavigation() = onMain {
        val view = paper(); val completed = mutableListOf<SampleChannels>(); val sheets = mutableListOf<String>()
        view.callbacks = CanvasCallbacks(onStroke = { sheet, samples, _ -> sheets += sheet; completed += samples; null })
        send(view, MotionEvent.ACTION_DOWN, 100, finger())
        send(view, MotionEvent.ACTION_MOVE, 110, finger(x = 120f))
        send(view, MotionEvent.ACTION_UP, 120, finger(x = 120f))
        assertTrue(completed.isEmpty())
        send(view, MotionEvent.ACTION_DOWN, 200, finger())
        send(view, MotionEvent.ACTION_POINTER_DOWN or (1 shl MotionEvent.ACTION_POINTER_INDEX_SHIFT), 210, finger(), pen())
        send(view, MotionEvent.ACTION_MOVE, 220, finger(x = 900f), pen(x = 120f, y = 130f))
        send(view, MotionEvent.ACTION_POINTER_UP or (1 shl MotionEvent.ACTION_POINTER_INDEX_SHIFT), 230, finger(x = 950f), pen(x = 140f, y = 150f))
        assertEquals(1, completed.size); assertEquals(listOf("sheet"), sheets)
        assertEquals(listOf(100f, 120f, 140f).map { pageX(view, it) }, completed.single().x)
        assertEquals(listOf(0u, 10u, 20u), completed.single().elapsedMs)
        // Remaining palm must not jump viewport after pen-up.
        send(view, MotionEvent.ACTION_MOVE, 240, finger(x = 1200f))
        send(view, MotionEvent.ACTION_UP, 250, finger(x = 1200f))
        send(view, MotionEvent.ACTION_DOWN, 260, pen())
        send(view, MotionEvent.ACTION_UP, 270, pen())
        assertEquals(pageX(view, 100f), completed.last().x.first(), .001f)
        // Palm rule v1: a finger landing within 300 ms of pen-up neither pans nor taps.
        val before = view.viewport.mapping
        send(view, MotionEvent.ACTION_DOWN, 400, finger(y = 600f))
        send(view, MotionEvent.ACTION_MOVE, 410, finger(y = 100f))
        send(view, MotionEvent.ACTION_UP, 420, finger(y = 100f))
        assertEquals(before, view.viewport.mapping)
        // No gap or page padding: ink can start at the canvas's top edge.
        send(view, MotionEvent.ACTION_DOWN, 1000, pen(y = 1f)); send(view, MotionEvent.ACTION_UP, 1010, pen(y = 1f))
        assertEquals(3, completed.size)
    }
    @Test fun historicalSamplesAreOldestFirstAndCancelBackgroundOrLostContactNeverSave() = onMain {
        val view = paper(); val completed = mutableListOf<SampleChannels>()
        view.callbacks = CanvasCallbacks(onStroke = { _, samples, _ -> completed += samples; null })
        send(view, MotionEvent.ACTION_DOWN, 100, pen(x = 110f))
        event(MotionEvent.ACTION_MOVE, 110, pen(x = 120f)).useEvent { move ->
            move.addBatch(120, arrayOf(MotionEvent.PointerCoords().apply { x = 130f; y = 400f; pressure = .8f }), 0)
            view.onTouchEvent(move)
        }
        send(view, MotionEvent.ACTION_UP, 130, pen(x = 140f))
        assertEquals(listOf(110f, 120f, 130f, 140f).map { pageX(view, it) }, completed.single().x)
        assertEquals(listOf(0u, 10u, 20u, 30u), completed.single().elapsedMs)
        send(view, MotionEvent.ACTION_DOWN, 200, pen()); send(view, MotionEvent.ACTION_CANCEL, 210, pen())
        send(view, MotionEvent.ACTION_DOWN, 300, pen()); view.cancelGesture() // lifecycle pause
        send(view, MotionEvent.ACTION_UP, 310, pen())
        send(view, MotionEvent.ACTION_DOWN, 400, pen()); send(view, MotionEvent.ACTION_MOVE, 410, finger())
        send(view, MotionEvent.ACTION_UP, 420, finger())
        assertEquals(1, completed.size)
    }
    @Test fun swipeRightwardOnCanvasExposesInkBeyondThePortraitColumnAndRotationKeepsScale() = onMain {
        val view = paper()
        view.layout(0, 0, 1000, 2000)
        view.fit()
        val completed = mutableListOf<SampleChannels>()
        view.callbacks = CanvasCallbacks(onStroke = { sheet, samples, brush ->
            assertEquals("sheet", sheet)
            completed += samples
            InkPreview("wide", sheet, samples, brush)
        })
        val initial = view.viewport.mapping!!
        assertEquals(1600f, initial.toSheet(1000f, 0f).first, .001f)
        // Drag paper left to reveal the portion to its right. Three moves pass slop and establish focus.
        send(view, MotionEvent.ACTION_DOWN, 1000, finger(x = 900f))
        send(view, MotionEvent.ACTION_MOVE, 1100, finger(x = 850f))
        send(view, MotionEvent.ACTION_MOVE, 1200, finger(x = 100f))
        send(view, MotionEvent.ACTION_UP, 1300, finger(x = 100f))
        send(view, MotionEvent.ACTION_DOWN, 2000, pen(x = 900f))
        send(view, MotionEvent.ACTION_UP, 2010, pen(x = 920f))
        assertTrue(completed.single().x.all { it > 1600f })
        assertEquals(initial.scale, view.viewport.mapping!!.scale)
        // Rotation resets the left edge, not the zoom.
        view.layout(0, 0, 2000, 1000)
        assertEquals(initial.scale, view.viewport.mapping!!.scale)
        assertEquals(0f, view.viewport.mapping!!.tx)
        send(view, MotionEvent.ACTION_DOWN, 3000, pen(x = 100f))
        send(view, MotionEvent.ACTION_UP, 3010, pen(x = 120f))
        assertTrue(completed.last().x.all { it < 1600f })
    }

    @Test fun recreatedCanvasRestoresZoomButNotHorizontalPanForTheOpenNote() = onMain {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val state = NotesState(snapshot = NoteSnapshot("note", "Test", null,
            EntityHead("create", null), listOf(SheetView("sheet", "create")),
            emptyList(), 1u, EventCursor("stream", 1u), null, null, emptyList(), emptyList(), kind = NoteKind.NOTE))
        val recreated = NoteCanvasView(context).apply {
            restoredViewport = "note" to SheetMapping(1.3f, -900f, 0f)
            layout(0, 0, 2000, 1000)
            update(state, false)
        }
        assertEquals(1.3f, recreated.viewport.mapping!!.scale)
        assertEquals(0f, recreated.viewport.mapping!!.tx)
        val differentNote = NoteCanvasView(context).apply {
            restoredViewport = "other" to SheetMapping(1.3f, -900f, 0f)
            layout(0, 0, 2000, 1000)
            update(state, false)
        }
        assertEquals(1000f / 1600f, differentNote.viewport.mapping!!.scale)
    }

    /** Reading view closes the field before the editor is disposed: the second close must not read as empty text, which would be stored. */
    @Test fun aFieldAlreadyClosedHandsBackNothingRatherThanEmptyText() = onMain {
        val view = paper()
        view.beginTextEditing(TextDraft("note", null, null, "Typed words"), "Typed words", null) { _, _, _ -> }
        assertEquals("Typed words", view.endTextEditing())
        assertNull(view.endTextEditing())
    }
    private fun onMain(block: () -> Unit) = InstrumentationRegistry.getInstrumentation().runOnMainSync(block)
}
