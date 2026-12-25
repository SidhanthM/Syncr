package dev.syncr.prototype.notes

import android.graphics.Canvas
import android.graphics.Matrix
import android.graphics.RenderNode
import androidx.annotation.RequiresApi
import dev.syncr.core.Affine
import kotlin.math.ceil
import kotlin.math.floor

/**
 * Records the strokes moved by a selection gesture once in a [RenderNode] and draws it transformed each frame. It needs API
 * 29+ and a hardware canvas, and otherwise the strokes are drawn one by one.
 */
@RequiresApi(29)
internal class MovingInkLayer {
    private val node = RenderNode("moving ink").apply { setClipToBounds(false) }
    private val matrix = Matrix()
    private val values = FloatArray(9)
    private var left = 0f
    private var top = 0f
    // What the recording was made from; any change records again.
    private var ids: Set<String>? = null
    private var scale = 0f
    private var keys: List<Any?> = emptyList()

    /**
     * Records [ids] unless the recording already holds them for the same [scale] and [keys] (the inputs the strokes are drawn from).
     * [bounds] is where they lie in canvas units, or null when nothing is drawn. [draw] issues the strokes in canvas units.
     */
    fun ensure(ids: Set<String>, scale: Float, keys: List<Any?>, bounds: () -> Bounds?, draw: (Canvas) -> Unit) {
        if (ids === this.ids && scale == this.scale && keys.size == this.keys.size && keys.indices.all { keys[it] === this.keys[it] } &&
            node.hasDisplayList()) return
        this.ids = ids; this.scale = scale; this.keys = keys
        val b = bounds()
        if (b == null) { node.discardDisplayList(); return }
        left = floor(b.left); top = floor(b.top)
        val w = (ceil(b.right) - left).toInt().coerceAtLeast(1); val h = (ceil(b.bottom) - top).toInt().coerceAtLeast(1)
        node.setPosition(0, 0, w, h)
        val c = node.beginRecording(w, h)
        try {
            c.translate(-left, -top)
            draw(c)
        } finally {
            node.endRecording()
        }
    }

    /** Draws the recording moved by [by], on a canvas in canvas units. */
    fun draw(canvas: Canvas, by: Affine) {
        if (!node.hasDisplayList()) return
        values[0] = by.a.toFloat(); values[1] = by.c.toFloat(); values[2] = by.tx.toFloat()
        values[3] = by.b.toFloat(); values[4] = by.d.toFloat(); values[5] = by.ty.toFloat()
        values[6] = 0f; values[7] = 0f; values[8] = 1f
        matrix.setValues(values)
        canvas.save()
        canvas.concat(matrix)
        canvas.translate(left, top)
        canvas.drawRenderNode(node)
        canvas.restore()
    }

    /** The gesture ended: the list goes. */
    fun release() {
        if (ids == null) return
        ids = null; keys = emptyList()
        node.discardDisplayList()
    }
}
