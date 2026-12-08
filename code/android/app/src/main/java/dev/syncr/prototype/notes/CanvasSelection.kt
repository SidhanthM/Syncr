package dev.syncr.prototype.notes

import dev.syncr.core.Affine
import dev.syncr.core.Brush
import dev.syncr.core.BrushFamily
import dev.syncr.core.BrushSize
import dev.syncr.core.SampleChannels
import dev.syncr.core.StrokeView
import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.min

/**
 * The selection and its box (flow-v1 S.2), in canvas space (so one selection can span legacy sheets). Whatever the lasso
 * took, freeform or by box, becomes the bounding rectangle of the marks, padded 8 dp. A gesture on it (move, scale, stretch,
 * rotate) is only a visual transform until it is committed as one atomic command. Pure, so it is unit tested; [onMarks] stages
 * commands, [onCount] reports the size, [words] gives the rectangles of free text on screen, [onSnap] ticks when a turn lands on 45 degrees.
 */
internal class CanvasSelection(
    private val scene: CanvasScene,
    private val density: Float,
    private val slop: Float,
    private val onMarks: (MarkEdit) -> Boolean,
    private val onCount: (Int) -> Unit,
    private val words: () -> Map<String, Bounds> = { emptyMap() },
    private val onSnap: () -> Unit = {},
) {
    /**
     * What is selected: the marks' ids, the upright bounds of their content, where each text block's box is, and the freeform lasso's own
     * shape when the selection was drawn with one (null: shown as the box).
     */
    private class Selected(val ids: Set<String>, val content: Bounds, val texts: Map<String, Bounds>, val revision: Long = 0L, val ink: Brush? = null,
        val outline: List<Pt>? = null)

    private var selected: Selected? = null
    /** Copies that were just staged and are selected as soon as the saved note has them. */
    private var waiting: Set<String> = emptySet()

    /** The uncommitted canvas-space gesture, or null when none is in progress. */
    var gesture: Affine? = null
        private set
    /** The turn in progress sits on a snap angle. */
    var snapped = false
        private set

    // Gesture state, captured when it begins.
    private var mapping = SheetMapping(1f, 0f, 0f)
    private var startScreen: Pt = 0f to 0f
    private var start: Pt = 0f to 0f
    private var handle = BoxHandle.MOVE
    private var rect = Bounds(0f, 0f, 0f, 0f)
    private var moved = false

    val ids: Set<String> get() = selected?.ids.orEmpty()
    val isEmpty get() = selected == null

    fun clear() {
        val had = selected != null
        selected = null
        waiting = emptySet()
        gesture = null
        if (had) onCount(0)
    }

    /** Clears the selection when any of its marks was deleted or is gone. */
    fun dropIfStale() {
        if (waiting.isNotEmpty()) {
            if (waiting.all { isLive(it) }) { val ids = waiting; waiting = emptySet(); select(ids) }
            return
        }
        val current = selected ?: return
        if (current.ids.any { !isLive(it) }) { clear(); return }
        // The saved note has caught up with something (a pasted copy's own transform arrives a command after the copy): fit the box to what is there now.
        if (gesture == null && current.revision != scene.revision) {
            val rects = words()
            val texts = current.ids.mapNotNull { id -> (rects[id] ?: current.texts[id])?.let { id to it } }.toMap()
            contentBounds(current.ids, texts)?.let { selected = Selected(current.ids, it, texts, scene.revision, inkOf(current.ids), current.outline) }
        }
    }

    private fun isLive(id: String) = scene.isLive(id) || scene.text(id) != null

    /** Selects the copies just staged, once the note holds them. */
    fun selectWhenSaved(ids: Set<String>) {
        clear()
        waiting = ids
        dropIfStale()
    }

    /** Selects what the lasso [polygon] encloses (a path or a dragged rectangle), or clears. [keepShape]: the selection shows the polygon itself. */
    fun selectLasso(polygon: List<Pt>, keepShape: Boolean = false) {
        val strokes = scene.strokesInLasso(polygon)
        val rects = words()
        val texts = scene.liveTexts().filter { block ->
            val r = rects[block.id] ?: return@filter false
            polygon.size >= 3 && pointInPolygon((r.left + r.right) / 2, (r.top + r.bottom) / 2, polygon)
        }.map { it.id }
        if (strokes.isEmpty() && texts.isEmpty()) {
            clear()
            return
        }
        select(strokes + texts, if (keepShape) polygon.toList() else null)
    }

    private fun select(ids: Set<String>, outline: List<Pt>? = null) {
        val rects = words()
        val texts = ids.mapNotNull { id -> rects[id]?.let { id to it } }.toMap()
        val content = contentBounds(ids, texts) ?: run { clear(); return }
        selected = Selected(ids, content, texts, scene.revision, inkOf(ids), outline)
        onCount(ids.size)
    }

    /** Long-press: selects one stroke. */
    fun selectStroke(id: String, mapping: SheetMapping): Boolean {
        if (scene.stroke(id) == null || scene.samples(id) == null) return false
        select(setOf(id))
        return selected != null
    }

    private fun contentBounds(ids: Set<String>, texts: Map<String, Bounds>): Bounds? {
        var l = Float.POSITIVE_INFINITY; var t = Float.POSITIVE_INFINITY
        var r = Float.NEGATIVE_INFINITY; var b = Float.NEGATIVE_INFINITY
        for (id in ids) {
            val stroke = scene.stroke(id)
            val samples = scene.samples(id)
            val box = if (stroke != null && samples != null) inkBounds(stroke, samples, scene.canvasTransformOf(id, stroke.sheetId)) else texts[id]
            box ?: continue
            l = min(l, box.left); t = min(t, box.top); r = max(r, box.right); b = max(b, box.bottom)
        }
        return if (l.isFinite()) Bounds(l, t, r, b) else null
    }

    /** Where a stroke's ink lies once placed by [affine], its brush radius included; null without samples. */
    private fun inkBounds(stroke: StrokeView, samples: SampleChannels, affine: Affine): Bounds? =
        StrokeBounds.placed(samples, affine, brushWidth(stroke.brush) / 2 * hypot(affine.b, affine.d).toFloat())

    /** The one ink everything selected is written in (a pen brush carrying it), or null when the selection is mixed. */
    private fun inkOf(ids: Set<String>): Brush? {
        var found: Brush? = null
        for (id in ids) {
            val b = scene.stroke(id)?.brush?.let { Brush(BrushFamily.PEN, BrushSize.MEDIUM, it.colour, customInk = it.customInk) }
                ?: scene.text(id)?.style?.let { Brush(BrushFamily.PEN, BrushSize.MEDIUM, it.colour) } ?: continue
            if (found == null) found = b else if (found != b) return null
        }
        return found
    }

    /** The selection's single ink (see [inkOf]), or null when mixed or nothing is selected. */
    val ink: Brush? get() = selected?.ink

    private fun pad(m: SheetMapping) = 8f * density / m.scale
    private fun reach(m: SheetMapping) = 20f * density / m.scale
    private fun rotateOffset(m: SheetMapping) = 28f * density / m.scale

    /** The resting box: content padded, upright. */
    fun box(m: SheetMapping): Bounds? = selected?.let { SelectionBox.around(it.content, pad(m)) }

    /**
     * What a touch at canvas ([cx], [cy]) takes hold of: a handle or the inside of the box; for a freeform selection (no handles) the
     * inside of its shape or of its content's bounds, a move. Null when it misses the selection.
     */
    private fun hitAt(selection: Selected, cx: Float, cy: Float, m: SheetMapping): BoxHandle? {
        val outline = selection.outline ?: return SelectionBox.hit(SelectionBox.around(selection.content, pad(m)), cx, cy, reach(m), rotateOffset(m))
        return if (pointInPolygon(cx, cy, outline) || selection.content.inflate(pad(m)).contains(cx, cy)) BoxHandle.MOVE else null
    }

    /** Starts a gesture on a handle or inside the box (a move). False when the touch is not on the box. */
    fun beginGesture(x: Float, y: Float, mapping: SheetMapping?): Boolean {
        val selection = selected ?: return false
        val m = mapping ?: return false
        val (cx, cy) = m.toSheet(x, y)
        val r = SelectionBox.around(selection.content, pad(m))
        val h = hitAt(selection, cx, cy, m) ?: return false
        this.mapping = m
        start = cx to cy
        startScreen = x to y
        handle = h
        rect = r
        moved = false
        snapped = false
        gesture = IDENTITY
        return true
    }

    /** Follows the pointer once it leaves touch slop. */
    fun updateGesture(x: Float, y: Float) {
        if (gesture == null) return
        if (!moved && hypot(x - startScreen.first, y - startScreen.second) < slop) return
        val now = mapping.toSheet(x, y)
        moved = true
        val g = SelectionBox.gesture(rect, handle, start, now)
        if (g.snapped && !snapped) onSnap()
        snapped = g.snapped
        gesture = g.affine
    }

    // Pinch: two fingers scale and turn the selection about their middle, and the middle carries it, from what the gesture had done so far.
    private var pinchBase = IDENTITY
    private var pinchFrom: Pt = 0f to 0f
    private var pinchSpan = 1f
    /** The fingers' direction last seen, and how far they have turned since the pinch began (unwrapped past half a turn). */
    private var pinchAngle = 0.0
    private var pinchTurn = 0.0

    /** Whether a pinch whose fingers' middle is at screen ([x], [y]) scales the selection: the middle is on it. */
    fun pinchable(x: Float, y: Float, mapping: SheetMapping?): Boolean {
        val selection = selected ?: return false
        val m = mapping ?: return false
        val (cx, cy) = m.toSheet(x, y)
        return hitAt(selection, cx, cy, m) != null || SelectionBox.around(selection.content, pad(m)).inflate(reach(m)).contains(cx, cy)
    }

    /** Two fingers at screen ([x0], [y0]) and ([x1], [y1]) start scaling the selection; a move in progress carries on under it. */
    fun beginPinch(x0: Float, y0: Float, x1: Float, y1: Float, mapping: SheetMapping?): Boolean {
        if (selected == null) return false
        val m = gesture?.let { this.mapping } ?: mapping ?: return false
        this.mapping = m
        pinchBase = gesture?.takeIf { moved } ?: IDENTITY
        val (ax, ay) = m.toSheet(x0, y0); val (bx, by) = m.toSheet(x1, y1)
        pinchFrom = (ax + bx) / 2 to (ay + by) / 2
        pinchSpan = hypot(bx - ax, by - ay).coerceAtLeast(1f)
        pinchAngle = kotlin.math.atan2((by - ay).toDouble(), (bx - ax).toDouble())
        pinchTurn = 0.0
        startScreen = (x0 + x1) / 2 to (y0 + y1) / 2
        snapped = false
        gesture = pinchBase
        return true
    }

    /**
     * The fingers moved: the selection is scaled by how far they spread or closed and turned as they twist (snapping to 45 degrees, as
     * the turn handle does, so a plain pinch stays upright), about where their middle began, and it follows the middle.
     */
    fun updatePinch(x0: Float, y0: Float, x1: Float, y1: Float) {
        if (gesture == null) return
        val (ax, ay) = mapping.toSheet(x0, y0); val (bx, by) = mapping.toSheet(x1, y1)
        val s = (hypot(bx - ax, by - ay) / pinchSpan).coerceIn(PINCH_MIN, PINCH_MAX).toDouble()
        val angle = kotlin.math.atan2((by - ay).toDouble(), (bx - ax).toDouble())
        var step = angle - pinchAngle
        while (step > kotlin.math.PI) step -= 2 * kotlin.math.PI
        while (step < -kotlin.math.PI) step += 2 * kotlin.math.PI
        pinchAngle = angle; pinchTurn += step
        val (turn, onSnap) = SelectionBox.snapAngle(pinchTurn)
        val mx = (ax + bx) / 2.0; val my = (ay + by) / 2.0
        if (!moved && hypot((x0 + x1) / 2 - startScreen.first, (y0 + y1) / 2 - startScreen.second) < slop &&
            kotlin.math.abs(s - 1) < 0.02 && turn == 0.0) return
        moved = true
        if (onSnap && !snapped && turn != 0.0) onSnap()
        snapped = onSnap && turn != 0.0
        val c = kotlin.math.cos(turn) * s; val sn = kotlin.math.sin(turn) * s
        val px = pinchFrom.first.toDouble(); val py = pinchFrom.second.toDouble()
        val pinch = Affine(c, sn, -sn, c, mx - (c * px - sn * py), my - (sn * px + c * py))
        gesture = compose(pinch, pinchBase)
    }

    /** Ends the gesture with one atomic command, or nothing if it didn't move. */
    fun commitGesture() {
        val committed = gesture ?: return
        gesture = null
        snapped = false
        val selection = selected ?: return
        if (!moved || isIdentity(committed)) return
        if (onMarks(MarkEdit.Transform(selection.ids, committed, scene.placement, scene.shifts))) {
            val strokes = selection.ids.filter { scene.stroke(it) != null }.toSet()
            scene.handOffTransform(strokes, committed)
            val texts = selection.texts.mapValues { (_, r) ->
                val (nx, ny) = transformedPoint(r.left, r.top, committed)
                val dx = nx - r.left; val dy = ny - r.top
                Bounds(r.left + dx, r.top + dy, r.right + dx, r.bottom + dy)
            }
            val content = contentBounds(selection.ids, texts) ?: return
            selected = Selected(selection.ids, content, texts, scene.revision, selection.ink, selection.outline?.let { transformPolygon(it, committed) })
        }
    }

    /** Abandons the gesture; the marks snap back. */
    fun cancelGesture() {
        gesture = null
        snapped = false
    }

    /** One Style-panel change on everything selected: one command, one undo step. */
    fun style(change: StyleChange) {
        val selection = selected ?: return
        onMarks(MarkEdit.Style(selection.ids, change))
    }

    fun delete() {
        val selection = selected ?: return
        if (onMarks(MarkEdit.Delete(selection.ids))) {
            scene.handOffErase(selection.ids.filter { scene.stroke(it) != null }.toSet())
            clear()
        }
    }

    /** What is selected, as a clip: samples, brush, transform and text, in canvas units. Null when nothing is selected. */
    fun clip(): Clip? {
        val selection = selected ?: return null
        val items = ArrayList<ClipItem>()
        for (id in selection.ids) {
            val stroke = scene.stroke(id)
            val samples = scene.samples(id)
            if (stroke != null && samples != null) {
                val affine = scene.canvasTransformOf(id, stroke.sheetId)
                val b = inkBounds(stroke, samples, affine) ?: continue
                items += ClipStroke(stroke.sheetId, samples, stroke.brush, affine, b)
                continue
            }
            val block = scene.text(id) ?: continue
            val rect = selection.texts[id] ?: continue
            val (px, py) = scene.offsetOf(block.sheetId)
            items += ClipText(block.sheetId, block.text, block.width, block.style,
                block.originX + block.transform.tx.toFloat() + px, block.originY + block.transform.ty.toFloat() + py, rect)
        }
        return Clip(items).takeUnless { it.isEmpty }
    }

    /** Puts the selection on Syncr's clipboard. Returns whether anything was copied. */
    fun copy(): Boolean {
        val clip = clip() ?: return false
        SelectionClipboard.clip = clip
        return true
    }

    /** Copy, then delete. */
    fun cut() { if (copy()) delete() }

    /** A copy 24 units right and down, which becomes the selection. */
    fun duplicate(newIds: () -> String) {
        val clip = clip() ?: return
        val ids = clip.items.map { newIds() }
        if (onMarks(MarkEdit.Add(clip, DUPLICATE_SHIFT, null, scene.placement, ids))) selectWhenSaved(ids.toSet())
    }

    /** Pastes the clipboard's marks, its centre at [at] (canvas units), onto [sheetId] (null: each where it came from). */
    fun paste(at: Pt, sheetId: String?, clamp: Bounds? = null, newIds: () -> String): Boolean {
        val clip = SelectionClipboard.clip ?: return false
        val bounds = clip.bounds ?: return false
        var dx = at.first - (bounds.left + bounds.right) / 2
        var dy = at.second - (bounds.top + bounds.bottom) / 2
        if (clamp != null) {
            // Kept on the tapped page when it fits there.
            if (bounds.width <= clamp.width) dx = dx.coerceIn(clamp.left - bounds.left, clamp.right - bounds.right)
            if (bounds.height <= clamp.height) dy = dy.coerceIn(clamp.top - bounds.top, clamp.bottom - bounds.bottom)
        }
        val ids = clip.items.map { newIds() }
        if (!onMarks(MarkEdit.Add(clip, dx to dy, sheetId, scene.placement, ids))) return false
        selectWhenSaved(ids.toSet())
        return true
    }

    /** A tap on empty paper, outside the box and its handles, clears the selection. */
    fun tap(x: Float, y: Float, mapping: SheetMapping) {
        val selection = selected ?: return
        val (cx, cy) = mapping.toSheet(x, y)
        val r = SelectionBox.around(selection.content, pad(mapping))
        if (hitAt(selection, cx, cy, mapping) == null) clear()
    }

    /**
     * What to draw: the resting box and the transform a gesture in progress puts on it, the content's marks' text boxes with
     * the same transform, and the mapping to draw with (frozen while a gesture is in progress).
     */
    fun frame(current: SheetMapping): SelectionFrame? {
        val selection = selected ?: return null
        val m = if (gesture != null) mapping else current
        val resting = SelectionBox.around(selection.content, pad(m))
        val affine = gesture ?: IDENTITY
        return SelectionFrame(resting, affine, SelectionBox.quad(resting, affine), selection.texts.values.map { SelectionBox.quad(it, affine) },
            m, rotateOffset(m), gesture != null, selection.outline)
    }

    private companion object {
        val DUPLICATE_SHIFT: Pt = 24f to 24f
        /** How far one pinch may shrink or grow the selection. */
        const val PINCH_MIN = 0.1f
        const val PINCH_MAX = 20f
    }
}

/** The selection box to draw (flow-v1 S.2). [quad] is the box after any gesture, clockwise from the top left. */
internal class SelectionFrame(val resting: Bounds, val affine: Affine, val quad: List<Pt>, val texts: List<List<Pt>>,
    val mapping: SheetMapping, val rotateOffset: Float, val dragging: Boolean,
    /** The freeform lasso's shape at rest (canvas units), drawn instead of the box's outline; [affine] moves it with the content. */
    val outline: List<Pt>? = null)
