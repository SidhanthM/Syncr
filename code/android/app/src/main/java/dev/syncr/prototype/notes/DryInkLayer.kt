package dev.syncr.prototype.notes

import android.graphics.Canvas
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.Path
import androidx.core.graphics.withMatrix
import androidx.ink.rendering.android.canvas.CanvasStrokeRenderer
import androidx.ink.strokes.Stroke
import dev.syncr.core.Affine
import dev.syncr.core.Brush
import dev.syncr.core.SampleChannels
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * Dry ink: AndroidX Ink strokes built from canonical samples, a disposable rendering cache. The full
 * set is rebuilt off the UI thread while the previous strokes keep drawing. A stroke the cache lacks
 * comes from the wet layer's handoff, or is built in-frame within a small per-frame budget, or is
 * drawn as a plain measured path until the background build catches up.
 */
internal class DryInkLayer(
    private val scope: () -> CoroutineScope,
    /** Whether a preview is a stroke handoff still waiting for the next state. */
    private val isHandedOff: (String) -> Boolean,
    private val invalidate: () -> Unit,
) {
    /**
     * One cache entry, valid for one preview under one theme. [bounds] are
     * the stroke-local extents, computed when the entry is built so drawing can cull cheaply.
     */
    private class CachedInk(val preview: InkPreview, val dark: Boolean, val stroke: Stroke) {
        val bounds = StrokeBounds.of(preview.channels, brushWidth(preview.brush))
    }

    /** The strokes the cache is built for, in drawing order. */
    var previews = emptyList<InkPreview>()
        private set(value) { field = value; ids = value.mapTo(HashSet()) { it.id } }
    private var ids = emptySet<String>()

    /** Whether [previews] has the stroke [id]. */
    fun has(id: String) = id in ids

    var dark = false
        private set

    private var cache = emptyMap<String, CachedInk>()

    /** Ink handed over by the wet layer, or built in-frame, until the next cache build includes it. */
    private val extra = mutableMapOf<String, CachedInk>()
    private var job: Job? = null
    private var frameBudgetEnd = 0L

    private val renderer by lazy { CanvasStrokeRenderer.create() }
    private val local = Matrix()
    private val localValues = FloatArray(9)
    private val strokeToScreen = Matrix()
    private val measuredPath = Path()
    private val measuredPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeCap = Paint.Cap.ROUND
        strokeJoin = Paint.Join.ROUND
    }

    /** Rebuilds when the set of strokes or the theme changes. */
    fun show(next: List<InkPreview>, night: Boolean) {
        val themeChanged = night != dark
        dark = night
        if (next != previews || themeChanged) {
            previews = next
            rebuild()
        }
    }

    /** After re-attaching, the next [show] rebuilds everything. */
    fun forgetPreviews() {
        previews = emptyList()
    }

    /** A different note: no handed-over ink applies. */
    fun clearHandoffInk() {
        extra.clear()
    }

    fun cancel() {
        job?.cancel()
    }

    /** Keeps a finished wet stroke as this preview's dry ink until the cache has it. */
    fun adoptWetStroke(preview: InkPreview, dark: Boolean, stroke: Stroke) {
        val wanted = has(preview.id) || isHandedOff(preview.id)
        if (cache[preview.id]?.preview != preview && wanted) extra[preview.id] = CachedInk(preview, dark, stroke)
    }

    /**
     * False only when the stroke is cached and, placed by [affine], lies wholly outside the
     * canvas-space [view]. An uncached stroke (cold load) is always drawn.
     */
    fun isVisible(preview: InkPreview, affine: Affine, view: CullRect): Boolean {
        val bounds = entryFor(preview)?.bounds ?: return true
        return StrokeBounds.intersects(bounds, affine, view)
    }

    /** Where [preview] lies once placed by [affine], in canvas units: its cached bounds (or its samples', uncached) moved; null without samples. */
    fun placedBounds(preview: InkPreview, affine: Affine): Bounds? {
        val local = entryFor(preview)?.bounds ?: StrokeBounds.of(preview.channels, brushWidth(preview.brush)) ?: return null
        var l = Float.POSITIVE_INFINITY; var t = Float.POSITIVE_INFINITY; var r = Float.NEGATIVE_INFINITY; var b = Float.NEGATIVE_INFINITY
        for (corner in 0 until 4) {
            val x = if (corner == 0 || corner == 3) local.left else local.right
            val y = if (corner < 2) local.top else local.bottom
            val px = (affine.a * x + affine.c * y + affine.tx).toFloat(); val py = (affine.b * x + affine.d * y + affine.ty).toFloat()
            if (px < l) l = px
            if (px > r) r = px
            if (py < t) t = py
            if (py > b) b = py
        }
        return Bounds(l, t, r, b)
    }

    /** Starts this frame's in-frame build budget. */
    fun beginFrame() {
        frameBudgetEnd = System.nanoTime() + SYNC_BUDGET_NS
    }

    /** Draws one stroke. [canvas] maps canvas units to pixels at [scale]; [affine] places the stroke. */
    fun draw(canvas: Canvas, preview: InkPreview, affine: Affine, scale: Float) {
        place(affine)
        canvas.withMatrix(local) {
            // Zoomed far out a pen line is under a pixel and would vanish: draw it as a plain line a pixel and a bit wide.
            val hairline = brushWidth(preview.brush) * scale < MIN_PIXELS
            val stroke = if (hairline) null else inkFor(preview)
            if (stroke != null) {
                // The renderer picks its tessellation detail from the full stroke-to-screen transform.
                strokeToScreen.set(local)
                strokeToScreen.postScale(scale, scale)
                renderer.draw(this, stroke, strokeToScreen)
            } else {
                drawMeasured(this, preview.channels, preview.brush, if (hairline) MIN_PIXELS / scale else brushWidth(preview.brush))
            }
        }
    }

    private fun place(affine: Affine) {
        localValues[0] = affine.a.toFloat()
        localValues[1] = affine.c.toFloat()
        localValues[2] = affine.tx.toFloat()
        localValues[3] = affine.b.toFloat()
        localValues[4] = affine.d.toFloat()
        localValues[5] = affine.ty.toFloat()
        localValues[6] = 0f
        localValues[7] = 0f
        localValues[8] = 1f
        local.setValues(localValues)
    }

    /** Draws an in-progress stroke directly, for when the wet layer is not attached. */
    fun drawLive(canvas: Canvas, channels: SampleChannels, brush: Brush, scale: Float, affine: Affine = IDENTITY) {
        place(affine)
        canvas.withMatrix(local) {
            strokeToScreen.set(local)
            strokeToScreen.postScale(scale, scale)
            renderer.draw(this, InkBrushes.stroke(channels, InkBrushes.brush(brush, dark)), strokeToScreen)
        }
    }

    private fun rebuild() {
        val wanted = previews
        val night = dark
        val reusable = cache.values + extra.values
        job?.cancel()
        job = scope().launch {
            val built = withContext(Dispatchers.Default) {
                // By ID, then a preview comparison that is usually by identity: hashing whole previews would
                // walk every stroke's samples on each rebuild.
                val old = reusable.filter { it.dark == night }.associateBy { it.preview.id }
                wanted.associate { preview ->
                    ensureActive()
                    preview.id to (old[preview.id]?.takeIf { it.preview == preview } ?: makeInk(preview, night))
                }
            }
            cache = built
            extra.keys.retainAll { id -> id !in built && isHandedOff(id) }
            invalidate()
        }
    }

    private fun entryFor(preview: InkPreview): CachedInk? =
        cache[preview.id]?.takeIf { it.preview == preview } ?: extra[preview.id]?.takeIf { it.preview == preview }

    private fun inkFor(preview: InkPreview): Stroke? {
        entryFor(preview)?.let { return it.stroke }
        if (System.nanoTime() > frameBudgetEnd) return null
        return makeInk(preview, dark).also { extra[preview.id] = it }.stroke
    }

    private fun makeInk(preview: InkPreview, night: Boolean) =
        CachedInk(preview, night, InkBrushes.stroke(preview.channels, InkBrushes.brush(preview.brush, night)))

    /** Cold-load placeholder only, while a large note's dry ink is still being built. */
    private fun drawMeasured(canvas: Canvas, samples: SampleChannels, brush: Brush, width: Float = brushWidth(brush)) {
        measuredPaint.color = inkColour(brush, dark)
        measuredPaint.strokeWidth = width
        if (samples.x.size == 1) {
            canvas.drawPoint(samples.x[0], samples.y[0], measuredPaint)
            return
        }
        measuredPath.rewind()
        for (i in samples.x.indices) {
            if (i == 0) measuredPath.moveTo(samples.x[i], samples.y[i]) else measuredPath.lineTo(samples.x[i], samples.y[i])
        }
        canvas.drawPath(measuredPath, measuredPaint)
    }

    private companion object {
        /** In-frame dry-ink builds per frame (cold load); the rest come from the background build. */
        const val SYNC_BUDGET_NS = 4_000_000L
        /** Below this many pixels wide a stroke is drawn as a plain line this wide. */
        const val MIN_PIXELS = 1.2f
    }
}
