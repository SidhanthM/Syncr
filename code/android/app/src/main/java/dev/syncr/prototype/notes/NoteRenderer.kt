package dev.syncr.prototype.notes

import android.graphics.Canvas
import android.graphics.RectF
import android.os.Build
import androidx.core.graphics.withClip
import dev.syncr.core.Affine
import dev.syncr.prototype.canvas.CanvasMode
import dev.syncr.prototype.canvas.UnitRect
import dev.syncr.prototype.ui.theme.PaperPalette

/**
 * What one frame of a note is drawn with: the mapping from canvas units to the destination's pixels, the destination's
 * size, and the note's layout. The destination is the canvas' own (0, 0, [width], [height]); to draw into another
 * rectangle of a bigger canvas, translate and clip to it first. One instance is kept and refilled each frame, so a frame
 * allocates nothing.
 */
internal class NoteFrame {
    /** Canvas units to destination pixels. */
    var mapping = SheetMapping(1f, 0f, 0f)
    var width = 0
    var height = 0
    var density = 1f
    /** The theme's dark paper, which decides the desk, the paper's colour (when the page sets none) and the ink's. */
    var dark = false
    /** The note's pages, as the core laid them out; empty for the legacy open-ended column (and a canvas). */
    var spots: List<PageSpot> = emptyList()
    /** Where the text sits on the paper: its sheet's page place. */
    var textOffset: Placement = 0f to 0f
    /** The paper of a legacy column ([spots] empty): the geometry's rectangles. */
    var columnPaper: List<CanvasRect> = emptyList()
    /** Set for an unbounded canvas note: no page, no clip. */
    var canvasMode: CanvasMode? = null
}

/** How far past the view's sides a one-page column's paper is drawn, px, so its edge lines stay out of sight. */
private const val OFF_SCREEN = 8f

/**
 * What a drawn note asks of the screen that owns its editing state. The editing view fills this in with its pen, wet-ink,
 * selection and text-field state; a view-only user passes [NONE]. Nothing here is owned by the renderer.
 */
internal interface NoteOverlay {
    /** The open text field's box in the text's units, cut out of the text while the page's own copy of its words is still drawn. */
    val fieldBounds: RectF? get() = null
    /** The text block the field is editing. */
    val editingBlock: String? get() = null
    /** A selection is being moved: strokes are not where the canvas note's grid index has them. */
    val inkMoving: Boolean get() = false
    /** The stroke as shown now: restyled while the Style panel's slider is held, else [drawn] itself. */
    fun restyled(drawn: InkPreview): InkPreview = drawn
    /** A stroke the editing view draws elsewhere (erased under the pen, still on a wet layer). */
    fun hidden(id: String): Boolean = false
    /** Where the stroke [id] is drawn: [affine] (its canvas transform), moved by a selection gesture in progress. */
    fun placed(id: String, affine: Affine): Affine = affine
    /** The strokes a selection gesture is moving (empty: none); the renderer may draw them as one recorded layer moved by [movingBy]. */
    val moving: Set<String> get() = emptySet()
    /** The selection gesture's transform while one is in progress. */
    val movingBy: Affine? get() = null
    /**
     * The pen's stroke in progress, drawn as dry ink when no wet layer shows it. Called inside the page's clip, in that
     * page's sheet units ([sheetId]), or in canvas units with [sheetId] null for a legacy column and a canvas note.
     */
    fun drawLive(canvas: Canvas, sheetId: String?, scale: Float) {}

    object NONE : NoteOverlay
}

/**
 * The drawing half of the note canvas: paper and pages, the typed text with its margin notes and pictures
 * ([TextLayer]), and dry ink ([DryInkLayer]), drawn for the part of the note a [NoteFrame]'s mapping shows. It reads
 * input and editing state only through [NoteOverlay], owns no gesture and no View, and draws nothing wet. Its collaborators
 * ([scene], [text], [dry]) are the caches and are kept by the caller, which loads and rebuilds them (`CanvasScene.load`,
 * `TextLayer.show`, `DryInkLayer.show`); this class only draws what they hold.
 *
 * [requestFrame] is asked to draw another frame while the text's page-change dissolve runs.
 */
internal class NoteRenderer(
    private val scene: CanvasScene,
    private val text: TextLayer,
    private val dry: DryInkLayer,
    private val requestFrame: () -> Unit,
) {
    private val paper = PagePaper()
    private val pageRect = RectF()
    /** The visible canvas in canvas units, refreshed each draw (reused, no per-frame allocation). */
    private val viewRect = CullRect()
    private val textView = CullRect()
    private var inkGroupsFor: List<InkPreview>? = null
    private var inkGroupsSpots: List<PageSpot>? = null
    private var inkGroups = emptyMap<String, List<InkPreview>>()
    /** The strokes a selection gesture moves, as one recorded layer ([MovingInkLayer]); null before API 29. */
    private val movingLayer: Any? = if (Build.VERSION.SDK_INT >= 29) MovingInkLayer() else null
    /** This frame: the strokes [movingLayer] draws, skipped one by one; null when it draws none. */
    private var movingNow: Set<String>? = null

    /** The desk behind the pages (not drawn for a canvas note). */
    fun drawDesk(canvas: Canvas, dark: Boolean) = canvas.drawColor(PaperPalette.desk(dark))

    /**
     * Draws the note's paper, text and dry ink for [frame]. A canvas note ([NoteFrame.canvasMode]) is drawn with its own
     * background; pages and the legacy column leave the desk to [drawDesk].
     */
    fun draw(canvas: Canvas, frame: NoteFrame, overlay: NoteOverlay = NoteOverlay.NONE) {
        dry.beginFrame()
        val m = frame.mapping
        movingNow = prepareMoving(canvas, m.scale, overlay)
        val mode = frame.canvasMode
        if (mode != null) { drawUnbounded(canvas, frame, overlay, mode); return }
        viewRect.set(-m.tx / m.scale, -m.ty / m.scale, (frame.width - m.tx) / m.scale, (frame.height - m.ty) / m.scale)
        if (frame.spots.isEmpty()) drawColumn(canvas, frame, overlay) else drawPages(canvas, frame, overlay)
    }

    /** A one-page column: paper from its top edge down past the bottom of the screen and across the whole view, its margins included. */
    private fun drawColumn(canvas: Canvas, f: NoteFrame, overlay: NoteOverlay) {
        val m = f.mapping
        // The column has no sides: its paper is drawn for what the view shows, and a little past it so no edge line is on screen.
        for (page in f.columnPaper) paper.draw(canvas, m, page.copy(left = (-m.tx - OFF_SCREEN) / m.scale, right = (f.width - m.tx + OFF_SCREEN) / m.scale),
            null, f.dark, f.width, f.height, f.density, edges = false)
        pageRect.set(0f, m.ty, f.width.toFloat(), f.height.toFloat())
        canvas.withClip(pageRect) {
            translate(m.tx, m.ty)
            scale(m.scale, m.scale)
            save()
            // Until the page's own copy of the words has been rebuilt without them, the field covers them.
            overlay.fieldBounds?.let { if (!text.hides(overlay.editingBlock)) clipOutRect(it) }
            clipRect(0f, 0f, LegacyPage.WIDTH, viewRect.bottom) // the margins are for ink; the text keeps to its column
            text.draw(this, viewRect) // finished bands only; never waits for layout
            if (text.drawDissolves()) requestFrame()
            restore()
            trace(TraceNames.DRY_DRAW) {
                // The visible part of the canvas, to skip strokes wholly off screen.
                dry.previews.forEach { drawStroke(this, it, m.scale, overlay) }
                scene.strokeHandoffs.forEach { handoff ->
                    if (dry.previews.none { it.id == handoff.id }) drawStroke(this, handoff, m.scale, overlay)
                }
            }
            overlay.drawLive(this, null, m.scale)
            drawMoving(this, overlay)
        }
    }

    /** Pages: each page's paper and pattern, then the text (which may sit off the page, like margin notes), then each page's ink clipped to it. */
    private fun drawPages(canvas: Canvas, f: NoteFrame, overlay: NoteOverlay) {
        val m = f.mapping
        val spots = f.spots
        val (textX, textY) = f.textOffset
        for (spot in spots) {
            val r = spot.rect
            if (m.tx + r.right * m.scale < 0 || m.tx + r.left * m.scale > f.width || m.ty + r.bottom * m.scale < 0 || m.ty + r.top * m.scale > f.height) continue
            paper.draw(canvas, m, r, spot.resolved.resolvedStyle, f.dark, f.width, f.height, f.density)
        }
        canvas.save()
        canvas.translate(m.tx, m.ty)
        canvas.scale(m.scale, m.scale)
        canvas.save()
        canvas.translate(textX, textY)
        textView.set(viewRect.left - textX, viewRect.top - textY, viewRect.right - textX, viewRect.bottom - textY)
        overlay.fieldBounds?.let { if (!text.hides(overlay.editingBlock)) canvas.clipOutRect(it) }
        text.draw(canvas, textView)
        if (text.drawDissolves()) requestFrame()
        canvas.restore()
        trace(TraceNames.DRY_DRAW) {
            val groups = inkByPage(spots)
            for (spot in spots) {
                if (spot.right < viewRect.left || spot.x > viewRect.right || spot.bottom < viewRect.top || spot.y > viewRect.bottom) continue
                canvas.save()
                canvas.clipRect(spot.x, spot.y, spot.right, spot.bottom)
                groups[spot.sheetId]?.forEach { drawStroke(canvas, it, m.scale, overlay) }
                scene.strokeHandoffs.forEach { handoff ->
                    if (ownerPage(spots, handoff.sheetId) == spot.sheetId && dry.previews.none { it.id == handoff.id }) drawStroke(canvas, handoff, m.scale, overlay)
                }
                overlay.drawLive(canvas, spot.sheetId, m.scale)
                canvas.restore()
            }
        }
        // Over every page, unclipped while it moves; each page clips it again once it is let go.
        drawMoving(canvas, overlay)
        canvas.restore()
    }

    /** The page whose ink a sheet's strokes are drawn with: itself, or page 1 for an older sheet inside it. */
    private fun ownerPage(spots: List<PageSpot>, sheetId: String): String? =
        if (spots.any { it.sheetId == sheetId }) sheetId else scene.firstSheet

    private fun inkByPage(spots: List<PageSpot>): Map<String, List<InkPreview>> {
        if (inkGroupsFor !== dry.previews || inkGroupsSpots !== spots) {
            inkGroups = dry.previews.groupBy { ownerPage(spots, it.sheetId) ?: "" }
            inkGroupsFor = dry.previews; inkGroupsSpots = spots
        }
        return inkGroups
    }

    /** The unbounded canvas: ruling on the paper, then text and ink culled to the view. No clip anywhere. (Selection and minimap are the editing view's.) */
    private fun drawUnbounded(canvas: Canvas, f: NoteFrame, overlay: NoteOverlay, mode: CanvasMode) {
        val m = f.mapping
        mode.drawBackground(canvas, PaperPalette.paper(f.dark))
        canvas.save()
        canvas.translate(m.tx, m.ty)
        canvas.scale(m.scale, m.scale)
        viewRect.set(-m.tx / m.scale, -m.ty / m.scale, (f.width - m.tx) / m.scale, (f.height - m.ty) / m.scale)
        canvas.save()
        overlay.fieldBounds?.let { if (!text.hides(overlay.editingBlock)) canvas.clipOutRect(it) }
        text.draw(canvas, viewRect)
        if (text.drawDissolves()) requestFrame()
        canvas.restore()
        trace(TraceNames.DRY_DRAW) {
            val previews = dry.previews
            // The grid index finds the strokes in view; a stroke moving under the finger is not where the index has it.
            val seen = if (previews === scene.previews && (!overlay.inkMoving || movingNow != null))
                mode.visible(UnitRect(viewRect.left.toDouble(), viewRect.top.toDouble(), viewRect.right.toDouble(), viewRect.bottom.toDouble())) else null
            if (seen != null) for (k in 0 until seen.size) previews.getOrNull(seen[k])?.let { drawStroke(canvas, it, m.scale, overlay) }
            else previews.forEach { drawStroke(canvas, it, m.scale, overlay) }
            scene.strokeHandoffs.forEach { handoff ->
                if (previews.none { it.id == handoff.id }) drawStroke(canvas, handoff, m.scale, overlay)
            }
        }
        overlay.drawLive(canvas, null, m.scale)
        drawMoving(canvas, overlay)
        canvas.restore()
    }

    /**
     * The moving layer for this frame: records the selection's strokes once per gesture (again only if what they are drawn from changes)
     * and returns their IDs, or releases it and returns null when no gesture runs or this canvas cannot replay a recording.
     */
    private fun prepareMoving(canvas: Canvas, scale: Float, overlay: NoteOverlay): Set<String>? {
        if (Build.VERSION.SDK_INT < 29) return null
        val layer = movingLayer as MovingInkLayer
        val ids = overlay.moving
        if (overlay.movingBy == null || ids.isEmpty() || !canvas.isHardwareAccelerated) { layer.release(); return null }
        val previews = dry.previews
        val handoffs = scene.strokeHandoffs
        fun strokes(): List<InkPreview> {
            val out = previews.filter { it.id in ids }
            val have = out.mapTo(HashSet()) { it.id }
            return out + handoffs.filter { it.id in ids && it.id !in have }
        }
        layer.ensure(ids, scale, listOf(previews, handoffs, dry.dark),
            bounds = {
                var l = Float.POSITIVE_INFINITY; var t = Float.POSITIVE_INFINITY; var r = Float.NEGATIVE_INFINITY; var b = Float.NEGATIVE_INFINITY
                for (p in strokes()) {
                    val box = dry.placedBounds(p, scene.canvasTransformOf(p.id, p.sheetId)) ?: continue
                    l = minOf(l, box.left); t = minOf(t, box.top); r = maxOf(r, box.right); b = maxOf(b, box.bottom)
                }
                if (l.isFinite()) Bounds(l, t, r, b) else null
            },
            draw = { c ->
                for (drawn in strokes()) {
                    val preview = overlay.restyled(drawn)
                    if (scene.isHidden(drawn.id) || overlay.hidden(drawn.id)) continue
                    dry.draw(c, preview, scene.canvasTransformOf(drawn.id, preview.sheetId), scale)
                }
            })
        return ids
    }

    /** The moving layer, moved by the gesture, on a canvas in canvas units. */
    private fun drawMoving(canvas: Canvas, overlay: NoteOverlay) {
        if (movingNow == null || Build.VERSION.SDK_INT < 29) return
        (movingLayer as MovingInkLayer).draw(canvas, overlay.movingBy ?: return)
    }

    private fun drawStroke(canvas: Canvas, drawn: InkPreview, scale: Float, overlay: NoteOverlay) {
        val id = drawn.id
        if (movingNow?.contains(id) == true) return
        val preview = overlay.restyled(drawn)
        // Erased (staged, handed off or under the eraser now), or still on the wet layer.
        if (scene.isHidden(id) || overlay.hidden(id)) return
        val affine = overlay.placed(id, scene.canvasTransformOf(id, preview.sheetId))
        if (!dry.isVisible(preview, affine, viewRect)) return
        dry.draw(canvas, preview, affine, scale)
    }
}
