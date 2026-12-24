package dev.syncr.prototype.notes

import dev.syncr.core.Affine
import dev.syncr.core.Brush
import dev.syncr.core.SampleChannels
import dev.syncr.core.StrokeView
import dev.syncr.core.TextBlockView
import dev.syncr.core.TextRole
import java.util.IdentityHashMap
import kotlin.math.hypot

/**
 * What the canvas shows, in canvas units: the core snapshot, the repository's staged edits, and
 * local handoffs. A handoff is an edit this view has just given the repository; it is drawn from
 * here until the state passed to [load] represents it, so no frame shows the old ink in between.
 * Pure (no Android types), so it is unit tested directly.
 */
internal class CanvasScene {
    private var state = NotesState()
    private var strokes = emptyMap<String, StrokeView>()
    private var pendingTransforms = emptyMap<String, Affine>()
    private var pendingHidden = emptySet<String>()

    /** Saved strokes (with staged restyles) followed by staged new strokes, in drawing order. */
    var previews = emptyList<InkPreview>()
        private set

    /** The sheet that receives all new ink. */
    var firstSheet: String? = null
        private set

    /** Live anchor positions `(columnLeft, paragraphBottom)` for text-anchored parametric sketches, keyed by anchor ID. */
    var sketchPlaces: Map<String, Pt> = emptyMap()
        set(value) {
            if (value == field) return
            field = value
            revision++
        }

    /** Where strokes with a home are shown, away from where they are stored: the words they belong to have moved. */
    var inkShifts: Map<String, Pt> = emptyMap()
        set(value) {
            if (value == field) return
            field = value
            revision++
        }

    /** The box of each stroke of the note as stored, its width included, for [NoteTextSceneBuilder]; empty while none has a home. */
    fun inkBoxes(): Map<String, dev.syncr.core.SketchRect> {
        if (state.snapshot?.companionItems?.none { it.body is dev.syncr.core.CompanionBody.Ink } != false) return emptyMap()
        return buildMap {
            for (preview in previews) {
                val bounds = sampleBounds.getOrPut(preview.channels) { StrokeBounds.of(preview.channels, 0f) } ?: continue
                if (isHidden(preview.id)) continue
                val affine = storedTransform(preview.id)
                val corners = bounds.corners().map { (x, y) -> transformedPoint(x, y, affine) }
                val half = brushWidth(preview.brush) / 2
                val across = half * hypot(affine.a, affine.c).toFloat()
                val down = half * hypot(affine.b, affine.d).toFloat()
                val left = corners.minOf { it.first } - across
                val top = corners.minOf { it.second } - down
                put(preview.id, dev.syncr.core.SketchRect(left, top, corners.maxOf { it.first } + across - left,
                    corners.maxOf { it.second } + down - top))
            }
        }
    }

    /** Synthesized parametric sketches cached by `(id, head)`, drawn translated by [sketchPlaces]. */
    var sketches: List<CachedSketch> = emptyList()
        private set
    private var sketchCache = emptyMap<String, CachedSketch>()
    /** The sketches' strokes by id, in drawing order: what the lasso and the eraser take of a sketch. */
    private var sketchInk = emptyMap<String, InkPreview>()
    private var sketchByStroke = emptyMap<String, CachedSketch>()

    /** Sheets of deleted pages: their ink is neither drawn nor selectable. */
    private var deadSheets = emptySet<String>()
    /** Changes whenever what is drawn, or where, may have: a new state, or a handoff. Caches built from the scene key on it. */
    var revision = 0L
        private set

    private val handedOffStrokes = mutableListOf<InkPreview>()
    private val handedOffIds = HashSet<String>()
    private var handedOffErases = emptySet<String>()
    private var handedOffTransforms = emptyMap<String, Affine>()

    val noteId: String? get() = state.snapshot?.noteId
    val closing: Boolean get() = state.closing
    val unsaved: Boolean get() = state.unsaved

    /** New strokes handed to the repository and not yet in [previews]. */
    val strokeHandoffs: List<InkPreview> get() = handedOffStrokes

    fun load(next: NotesState) {
        revision++
        state = next
        val snapshot = next.snapshot
        firstSheet = snapshot?.sheets?.firstOrNull()?.id
        deadSheets = snapshot?.pages.orEmpty().filter { it.tombstone }.map { it.sheetId }.toSet()
        strokes = snapshot?.strokes.orEmpty().associateBy { it.id }
        pendingTransforms = next.pending.flatMap { it.transforms.entries }.associate { it.key to it.value }
        val pendingRestyles = next.pending.flatMap { it.restyles.entries }.associate { it.key to it.value }
        pendingHidden = next.pending.flatMap { it.hidden }.toSet()
        previews = buildList {
            snapshot?.strokes?.forEach { stroke ->
                if (stroke.tombstone || stroke.sheetId in deadSheets) return@forEach
                val samples = next.samples[stroke.id] ?: return@forEach
                add(InkPreview(stroke.id, stroke.sheetId, samples, pendingRestyles[stroke.id] ?: stroke.brush))
            }
            next.pending.forEach { edit ->
                val preview = edit.preview ?: return@forEach
                if (none { it.id == preview.id }) add(preview)
            }
        }
        val sheetId = firstSheet ?: ""
        // A record still saving is drawn as it will be. Its edit's id is the head it will get, so it is synthesized once.
        val rewritten = HashMap<String, Pair<String, dev.syncr.core.CompanionBody.Sketch?>>()
        for (edit in next.pending) for ((id, body) in edit.sketches) rewritten[id] = edit.id to body
        val nextSketches = buildList {
            snapshot?.companionItems?.forEach { item ->
                if (item.tombstone) return@forEach
                val (head, body) = rewritten[item.id]
                    ?: (item.head.operationId to (item.body as? dev.syncr.core.CompanionBody.Sketch))
                if (body == null) return@forEach
                val cached = sketchCache[item.id]?.takeIf { it.head == head }
                    ?: synthesizeCachedSketch(item.id, head, body, sheetId)
                    ?: return@forEach
                add(cached)
            }
        }
        // A sketch written since the last load already shows what was handed off for its strokes, which keep their ids.
        val written = sketchCache.values.filter { old -> nextSketches.none { it.id == old.id && it.head == old.head } }
            .flatMapTo(HashSet()) { sketch -> sketch.strokes.map { it.id } }
        sketches = nextSketches
        sketchCache = nextSketches.associateBy { it.id }
        sketchByStroke = nextSketches.flatMap { sketch -> sketch.strokes.map { it.id to sketch } }.toMap()
        sketchInk = nextSketches.flatMap { it.strokes }.associateBy { it.id }
        // Keep eraser bounds only for ink that is still shown.
        val live = IdentityHashMap<SampleChannels, Bounds?>()
        for (preview in previews) if (hitBounds.containsKey(preview.channels)) live[preview.channels] = hitBounds[preview.channels]
        for (preview in handedOffStrokes) if (hitBounds.containsKey(preview.channels)) live[preview.channels] = hitBounds[preview.channels]
        for (sketch in sketchInk.values) if (hitBounds.containsKey(sketch.channels)) live[sketch.channels] = hitBounds[sketch.channels]
        hitBounds = live
        // Drop each handoff once the new state represents it.
        if (handedOffStrokes.isNotEmpty()) {
            val shown = previews.mapTo(HashSet()) { it.id }
            handedOffStrokes.removeAll { it.id in shown }
            handedOffIds.removeAll(shown)
        }
        val tombstoned = snapshot?.strokes.orEmpty().filter { it.tombstone }.map { it.id }
        handedOffErases = handedOffErases - (pendingHidden + tombstoned)
        handedOffTransforms = handedOffTransforms.filter { (id, affine) -> storedTransform(id) != affine }
        handedOffErases = handedOffErases - written
        handedOffTransforms = handedOffTransforms - written
    }

    fun clearHandoffs() {
        revision++
        handedOffStrokes.clear(); handedOffIds.clear()
        handedOffErases = emptySet()
        handedOffTransforms = emptyMap()
    }

    /** Forgets the handed-off strokes only; erases and moves not saved yet stay as shown. */
    fun clearStrokeHandoffs() {
        revision++
        handedOffStrokes.clear(); handedOffIds.clear()
    }

    /**
     * For a view whose moves are saved elsewhere (the pad's, by the Mac): [before] is where the saved note had each moved stroke
     * when the pen let go. Once it has any of them elsewhere, the move has arrived and the note is drawn as saved. True when it had.
     */
    fun releaseArrivedTransforms(before: Map<String, Affine>): Boolean {
        if (before.none { (id, at) -> storedTransform(id) != at }) return false
        releaseTransforms(before.keys)
        return true
    }

    /** Draws [ids] where the saved note has them, whatever was handed off. */
    fun releaseTransforms(ids: Set<String>) {
        revision++
        handedOffTransforms = handedOffTransforms - ids
    }

    fun handOffStroke(preview: InkPreview) {
        revision++
        handedOffStrokes += preview; handedOffIds += preview.id
    }

    fun handOffErase(ids: Set<String>) {
        revision++
        handedOffErases = handedOffErases + ids
    }

    /** Records a committed canvas-space [gesture] as each stroke's resulting sheet-local transform. */
    fun handOffTransform(ids: Set<String>, gesture: Affine) {
        revision++
        handedOffTransforms = handedOffTransforms + ids.associateWith { id ->
            // The gesture is made on the ink where it is shown; a resize has to take its shift along.
            val (dx, dy) = inkShifts[id] ?: (0f to 0f)
            compose(translation(-dx.toDouble(), -dy.toDouble()),
                compose(gesture, compose(translation(dx.toDouble(), dy.toDouble()), movedTransform(id))))
        }
    }

    fun hasStrokeHandoff(id: String): Boolean = id in handedOffIds

    fun stroke(id: String): StrokeView? = strokes[id]

    /** Free text blocks that can be selected: saved, not deleted, on a live page. Flowing note-body text never is. */
    fun liveTexts(): List<TextBlockView> = state.snapshot?.textBlocks.orEmpty().filter {
        it.role == TextRole.FREE && !it.tombstone && it.sheetId !in deadSheets && !isHidden(it.id)
    }

    fun text(id: String): TextBlockView? = liveTexts().firstOrNull { it.id == id }

    fun samples(id: String): SampleChannels? = state.samples[id]

    /** A saved stroke, or a sketch's, as ink (its stored brush); null when there is none. */
    fun ink(id: String): InkPreview? = strokes[id]?.let { s -> state.samples[id]?.let { InkPreview(id, s.sheetId, it, s.brush) } } ?: sketchInk[id]

    fun isSketchInk(id: String): Boolean = id in sketchInk

    /** The ids of every stroke the sketches draw. */
    val sketchStrokeIds: Set<String> get() = sketchInk.keys

    /** Where each sketch with a stroke in [ids] stands: [MarkEdit.sketches]. */
    fun sketchesTouched(ids: Set<String>): Map<String, Pt> =
        ids.mapNotNull { sketchByStroke[it] }.associate { it.id to sketchPlaceOf(it) }

    /** A saved stroke that has not been deleted. */
    fun isLive(id: String): Boolean = strokes[id]?.tombstone == false

    /** Deleted by a staged edit or a handoff, but not yet tombstoned by the core. */
    fun isHidden(id: String): Boolean = id in pendingHidden || id in handedOffErases

    /** The stroke's transform as it is to be saved: handoff, then staged edit, then saved. */
    fun movedTransform(id: String): Affine = handedOffTransforms[id] ?: storedTransform(id)

    /** Where the stroke is shown: its transform, then the shift its words give it. Everything that hits or draws ink asks this. */
    fun transformOf(id: String): Affine {
        val (dx, dy) = inkShifts[id] ?: return movedTransform(id)
        return compose(translation(dx.toDouble(), dy.toDouble()), movedTransform(id))
    }

    /** Live canvas translation for [sketch]: `(0, 0)` when pinned to canvas, else its anchor's live paragraph place. */
    fun sketchPlaceOf(sketch: CachedSketch): Pt = if (sketch.pinned) (0f to 0f) else (sketchPlaces[sketch.anchorId] ?: (0f to 0f))

    /** The room the page's stored parametric sketches keep under their paragraphs. */
    fun sketchRooms(): List<SketchRoom> {
        val note = state.snapshot ?: return emptyList()
        if (sketches.isEmpty()) return emptyList()
        return sketchRooms(note, sketches)
    }

    /** Sample bounds per stroke for the eraser's cull, by samples identity; pruned on [load]. */
    private var hitBounds = IdentityHashMap<SampleChannels, Bounds?>()
    private val sweepRect = CullRect()

    /** Sample bounds per stroke (by samples identity), so [lowestInk] never rescans samples it has seen. */
    private var sampleBounds = IdentityHashMap<SampleChannels, Bounds?>()

    /** [channels]' sample bounds, from [sampleBounds] when seen before, noted in [used] so they are kept. */
    private fun boundsOf(channels: SampleChannels, used: IdentityHashMap<SampleChannels, Bounds?>): Bounds? {
        val bounds = if (sampleBounds.containsKey(channels)) sampleBounds[channels] else StrokeBounds.of(channels, 0f)
        used[channels] = bounds
        return bounds
    }

    /** The lowest visible ink edge, including brush radius; 0 for an empty canvas. */
    fun lowestInk(): Float = inkReach().bottom

    /**
     * The visible ink's left, right and lowest edges, brush radius included, each from 0 (so an empty canvas is all zeros; the
     * top is always 0). Each stroke's sample bounds are computed once, so this is O(strokes) per call. The edges come from the
     * transformed bounds corners, which is exact for the move and scale transforms strokes get.
     */
    fun inkReach(): CanvasRect {
        var left = 0f
        var right = 0f
        var lowest = 0f
        val used = IdentityHashMap<SampleChannels, Bounds?>()
        fun visit(preview: InkPreview) {
            val bounds = boundsOf(preview.channels, used)
            if (bounds == null || isHidden(preview.id)) return
            val affine = transformOf(preview.id)
            val half = brushWidth(preview.brush) / 2
            val across = half * hypot(affine.a, affine.c).toFloat()
            val down = half * hypot(affine.b, affine.d).toFloat()
            for ((x, y) in bounds.corners()) {
                val (px, py) = transformedPoint(x, y, affine)
                left = minOf(left, px - across)
                right = maxOf(right, px + across)
                lowest = maxOf(lowest, py + down)
            }
        }
        previews.forEach(::visit)
        handedOffStrokes.forEach(::visit)
        for (sketch in sketches) {
            val place = sketchPlaceOf(sketch)
            val dx = place.first
            val dy = place.second
            left = minOf(left, sketch.bounds.left + dx)
            right = maxOf(right, sketch.bounds.right + dx)
            lowest = maxOf(lowest, sketch.bounds.bottom + dy)
        }
        sampleBounds = used // forgets strokes that are gone
        return CanvasRect(left, 0f, right, lowest)
    }

    /**
     * Where each of [previews] lies in canvas units, four doubles per preview (left, top, right, bottom, brush radius
     * included) written to [out], which is grown as needed and returned; NaN left for a hidden or empty stroke. Each
     * stroke's sample bounds are computed once, as for [lowestInk].
     */
    fun inkRects(out: DoubleArray): DoubleArray {
        val rects = if (out.size >= previews.size * 4) out else DoubleArray(previews.size * 4)
        val used = IdentityHashMap<SampleChannels, Bounds?>()
        previews.forEachIndexed { i, preview ->
            val bounds = boundsOf(preview.channels, used)
            val at = 4 * i
            if (bounds == null || isHidden(preview.id)) { rects[at] = Double.NaN; return@forEachIndexed }
            val affine = transformOf(preview.id)
            val radius = brushWidth(preview.brush) / 2 * hypot(affine.b, affine.d).toFloat()
            val a = affine.a.toFloat(); val bb = affine.b.toFloat(); val c = affine.c.toFloat(); val d = affine.d.toFloat()
            val tx = affine.tx.toFloat(); val ty = affine.ty.toFloat()
            var l = Float.POSITIVE_INFINITY; var t = Float.POSITIVE_INFINITY; var r = Float.NEGATIVE_INFINITY; var b = Float.NEGATIVE_INFINITY
            for (corner in 0 until 4) {
                val x = if (corner == 0 || corner == 3) bounds.left else bounds.right
                val y = if (corner < 2) bounds.top else bounds.bottom
                val px = a * x + c * y + tx; val py = bb * x + d * y + ty
                if (px < l) l = px; if (px > r) r = px; if (py < t) t = py; if (py > b) b = py
            }
            rects[at] = (l - radius).toDouble(); rects[at + 1] = (t - radius).toDouble()
            rects[at + 2] = (r + radius).toDouble(); rects[at + 3] = (b + radius).toDouble()
        }
        sampleBounds = used
        return rects
    }

    /** The topmost visible stroke within [radius] of a canvas point. */
    fun strokeAt(x: Float, y: Float, radius: Float): String? = sketchInk.values.lastOrNull { ink ->
        !isHidden(ink.id) && hitsStroke(x, y, radius, ink.channels, transformOf(ink.id))
    }?.id ?: state.snapshot?.strokes.orEmpty().lastOrNull { stroke ->
        isSelectable(stroke) && hits(stroke) { samples, affine -> hitsStroke(x, y, radius, samples, affine) }
    }?.id

    /**
     * Visible strokes the lasso [polygon] selects; none for fewer than three points. The polygon is prepared once ([LassoHit]); a stroke
     * whose placed bounds miss the lasso's is passed over without a point test, so the cost follows the strokes inside, not the note.
     */
    fun strokesInLasso(polygon: List<Pt>): Set<String> {
        val hit = LassoHit(polygon)
        val reach = hit.bounds ?: return emptySet()
        lassoRect.set(reach.left, reach.top, reach.right, reach.bottom)
        val ids = ArrayList<String>()
        val near = ArrayList<Pair<SampleChannels, Affine>>()
        fun test(id: String, sheetId: String, samples: SampleChannels) {
            val affine = transformOf(id)
            val local = hitBounds.getOrPut(samples) { StrokeBounds.of(samples, 0f) } ?: return
            if (!StrokeBounds.intersects(local, affine, lassoRect)) return
            ids += id; near += samples to affine
        }
        for (stroke in state.snapshot?.strokes.orEmpty()) {
            if (isSelectable(stroke)) test(stroke.id, stroke.sheetId, state.samples[stroke.id] ?: continue)
        }
        for (ink in sketchInk.values) if (!isHidden(ink.id)) test(ink.id, ink.sheetId, ink.channels)
        val taken = lassoTakes(polygon, near)
        return ids.filterIndexedTo(HashSet()) { i, _ -> taken[i] }
    }
    private val lassoRect = CullRect()

    /**
     * Visible strokes, other than [exclude], that the eraser's sweep from [from] to [to] touches: saved ink
     * in snapshot order, then strokes still saving, then strokes just handed off. Ink an earlier edit already
     * erased is skipped, so no stroke is ever deleted twice.
     */
    fun strokesSwept(from: Pt, to: Pt, exclude: Set<String>): List<String> {
        val hit = ArrayList<String>()
        fun test(ink: InkPreview) {
            if (ink.id in exclude || isHidden(ink.id) || ink.id in hit) return
            val reach = ERASER_RADIUS + brushWidth(ink.brush) / 2
            // Cheap first: most strokes lie nowhere near the sweep, so only their placed bounds are compared.
            val bounds = hitBounds.getOrPut(ink.channels) { StrokeBounds.of(ink.channels, 0f) } ?: return
            val affine = transformOf(ink.id)
            sweepRect.set(minOf(from.first, to.first) - reach, minOf(from.second, to.second) - reach,
                maxOf(from.first, to.first) + reach, maxOf(from.second, to.second) + reach)
            if (!StrokeBounds.intersects(bounds, affine, sweepRect)) return
            if (hitsSweep(from, to, reach, ink.channels, affine)) hit += ink.id
        }
        previews.forEach(::test)
        handedOffStrokes.forEach(::test)
        sketchInk.values.forEach(::test)
        return hit
    }

    fun storedTransform(id: String): Affine = pendingTransforms[id] ?: strokes[id]?.transform
        ?: sketchByStroke[id]?.let { val (x, y) = sketchPlaceOf(it); translation(x.toDouble(), y.toDouble()) } ?: IDENTITY

    private fun isSelectable(stroke: StrokeView) = !stroke.tombstone && stroke.sheetId !in deadSheets && !isHidden(stroke.id)

    private inline fun hits(stroke: StrokeView, test: (SampleChannels, Affine) -> Boolean): Boolean {
        val samples = state.samples[stroke.id] ?: return false
        return test(samples, transformOf(stroke.id))
    }

    companion object {
        /** Eraser reach beyond the stroke's own half-width, in canvas units (the Mac erases from the pad with the same). */
        val ERASER_RADIUS: Float get() = inkNumbers.eraserRadius
    }
}
