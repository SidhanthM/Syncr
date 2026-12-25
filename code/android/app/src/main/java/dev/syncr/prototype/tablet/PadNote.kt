package dev.syncr.prototype.tablet

import android.content.Context
import android.graphics.Canvas
import android.graphics.RectF
import android.view.ViewConfiguration
import dev.syncr.core.Affine
import dev.syncr.prototype.notes.Bounds
import dev.syncr.prototype.notes.CanvasSelection
import dev.syncr.prototype.notes.MarkEdit
import dev.syncr.prototype.notes.SelectionPaint
import dev.syncr.prototype.notes.compose
import dev.syncr.prototype.canvas.CanvasMode
import dev.syncr.prototype.link.CanvasRect
import dev.syncr.prototype.notes.CanvasScene
import dev.syncr.prototype.notes.DryInkLayer
import dev.syncr.prototype.notes.IDENTITY
import dev.syncr.prototype.notes.MacLayout
import dev.syncr.prototype.notes.InkPreview
import dev.syncr.prototype.notes.NoteCopy
import dev.syncr.prototype.notes.NoteFrame
import dev.syncr.prototype.notes.NoteTitle
import dev.syncr.prototype.notes.NoteOverlay
import dev.syncr.prototype.notes.NoteRenderer
import dev.syncr.prototype.notes.NotesRepository
import dev.syncr.prototype.notes.NotesState
import dev.syncr.prototype.notes.OpenPageGeometry
import dev.syncr.prototype.notes.SheetMapping
import dev.syncr.prototype.notes.TextLayer
import dev.syncr.prototype.ui.theme.PaperPalette
import androidx.ink.strokes.Stroke
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.isActive
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.flatMapLatest
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.mapLatest
import kotlin.math.abs
import kotlin.math.ceil

/**
 * The pad's note: a rectangle drawn from the phone's copy by the notes screen's [NoteRenderer], with its own caches. Draws
 * only; the Mac owns note and view, and the caller says which rectangle.
 *
 * [invalidate] runs on the main thread when something drawn is ready. Uncopied pen strokes ([setKept]) draw like handed-off
 * strokes (`CanvasScene.handOffStroke`); copy strokes [hidden] by the wet layer are omitted.
 */
internal class PadNoteLayer(private val context: Context, private val invalidate: () -> Unit, private val hidden: (String) -> Boolean = { false }) {
    private var scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val scene = CanvasScene()
    private val text = TextLayer(invalidate = invalidate, onExtent = { laidOut() }).apply { reduced = true } // no page-change dissolve on a pad
    private val dry = DryInkLayer(scope = { scope }, isHandedOff = scene::hasStrokeHandoff, invalidate = invalidate)
    private val renderer = NoteRenderer(scene, text, dry, requestFrame = invalidate)
    /** Sketches follow their text here as on the page. */
    private fun laidOut() {
        scene.sketchPlaces = text.sketchPlaces()
        invalidate()
    }
    private val frame = NoteFrame()
    private val density = context.resources.displayMetrics.density
    private val column = OpenPageGeometry().paper
    private var canvasMode: CanvasMode? = null

    private var shown: NoteCopy? = null
    private var shownMac: MacLayout? = null
    /** The pen's own strokes the pad draws until the copy holds them. */
    private var kept = emptyList<PadKeptInk>()
    private val overlay = object : NoteOverlay {
        override fun hidden(id: String): Boolean = this@PadNoteLayer.hidden(id)
        // A drag in progress, exactly as the notes screen shows its own.
        override val inkMoving: Boolean get() = selection.gesture != null
        override val moving: Set<String> get() = if (selection.gesture != null) selection.ids else emptySet()
        override val movingBy: Affine? get() = selection.gesture
        override fun placed(id: String, affine: Affine): Affine =
            selection.gesture?.takeIf { id in selection.ids }?.let { compose(it, affine) } ?: affine
    }

    /** The theme the pad shows the note in (the phone's). */
    var night = true
        private set

    /** The strokes the copy's sketches draw, which the eraser takes like any other. */
    val sketchStrokeIds: Set<String> get() = scene.sketchStrokeIds

    /**
     * The Mac's selection in the notes screen's selection class. A drag edits nothing: the Mac edits from the pen's path, and
     * the pad holds strokes where left until the copy syncs.
     */
    private val selection = CanvasSelection(scene, density, slop = ViewConfiguration.get(context).scaledTouchSlop.toFloat(),
        onMarks = { it is MarkEdit.Transform }, onCount = {}, words = ::textRects, onSnap = { onSnap() })
    private val selectionPaint = SelectionPaint(density, PaperPalette.accent(false))
    var accent: Int
        get() = selectionPaint.accent
        set(value) { selectionPaint.accent = value }
    var onSnap: () -> Unit = {}
    private var chosenNote: String? = null
    private var chosen = emptySet<String>()
    /** Where the copy had each moved stroke when the pen let go; empty: nothing is held. */
    private var held = emptyMap<String, Affine>()
    /** The note's place on the pad as last drawn, which the pen is measured in. */
    private val drawn = RectF()
    private var drawnStretch = 1f

    fun select(note: String?, ids: Set<String>) {
        if (note == chosenNote && ids == chosen) return
        chosenNote = note; chosen = ids
        selection.cancelGesture()
        dropHold()
    }

    /** The pen at pad pixel ([x], [y]): true when it takes hold of the box or one of its handles. */
    fun grab(x: Float, y: Float): Boolean = selection.beginGesture(x - drawn.left, (y - drawn.top) / drawnStretch, frame.mapping)

    fun drag(x: Float, y: Float) = selection.updateGesture(x - drawn.left, (y - drawn.top) / drawnStretch)

    fun cancelDrag() = selection.cancelGesture()

    /** Pen up: true when something moved and is now held until the Mac's move arrives or [dropHold]. */
    fun drop(): Boolean {
        // shortcut: two drags before the first one syncs show the first place for the moment between the two syncs.
        val before = chosen.filter { scene.ink(it) != null }.associateWith { scene.storedTransform(it) } + held
        selection.commitGesture()
        if (before.none { (id, at) -> scene.movedTransform(id) != at }) return false
        held = before
        return true
    }

    /** Draws the selected strokes where the copy has them. */
    fun dropHold() {
        scene.releaseTransforms(held.keys)
        held = emptyMap()
        refit()
        invalidate()
    }

    /** The box fits what is shown now; nothing when the Mac's selection is another note's. */
    private fun refit() {
        if (selection.gesture == null) selection.adopt(if (chosenNote == noteId) chosen else emptySet())
    }

    private fun textRects(): Map<String, Bounds> = buildMap {
        for (block in scene.liveTexts()) text.bounds(block.id)?.let { put(block.id, Bounds(it.left, it.top, it.right, it.bottom)) }
    }

    /** The note this layer shows, from the phone's copy or by the Mac's words alone, or null. */
    val noteId: String? get() = shown?.noteId

    /**
     * Main thread. Pen's finished strokes to draw, oldest first, handed to the scene with the wet layer's Ink stroke as dry
     * ink. Call after every [show].
     */
    fun setKept(next: List<PadKeptInk>) {
        kept = next
        val handed = scene.strokeHandoffs
        // Usually the pen has just finished one more: only that one is handed over.
        val grown = next.size >= handed.size && handed.indices.all { next[it].preview.id == handed[it].id }
        if (grown && next.size == handed.size) return
        if (!grown) scene.clearStrokeHandoffs()
        for (k in next.drop(handed.size)) {
            scene.handOffStroke(k.preview)
            val ink = k.stroke
            if (ink != null && k.dark == night) dry.adoptWetStroke(k.preview, k.dark, ink)
        }
        shiftInk()
        invalidate()
    }

    /** Ink whose words moved is shown, and swept, where the Mac shows it: the pen's own kept strokes too. */
    private fun shiftInk() {
        val mac = shownMac?.takeIf { it.noteId == scene.noteId }
        scene.inkShifts = mac?.inkShifts(scene.previews + scene.strokeHandoffs).orEmpty()
    }

    /**
     * Main thread. Shown stroke IDs (copy and kept) the eraser sweep touches, in [draw]'s units: within eraser radius plus
     * half brush width, as on the Mac.
     */
    fun sweep(from: Pair<Float, Float>, to: Pair<Float, Float>): List<String> = scene.strokesSwept(from, to, emptySet())

    /**
     * Main thread. Takes [copy] (null: none) and theme; caches catch up on their own threads. [mac] sets text where words
     * match, the rest as on the notes screen. By Bluetooth only it brings words too ([MacLayout.page]), even with no copy.
     */
    fun show(copy: NoteCopy?, night: Boolean, mac: MacLayout? = shownMac) {
        this.night = night
        shownMac = mac
        val page = if (mac == null) copy else mac.page(copy)
        val snapshot = page?.snapshot
        if (snapshot?.noteId != scene.noteId) { scene.clearHandoffs(); dry.clearHandoffInk(); held = emptyMap(); selection.cancelGesture() }
        shown = page
        if (snapshot == null) {
            scene.load(NotesState()); shiftInk(); text.show(null, night); dry.show(emptyList(), night)
            refit()
            return
        }
        val canvas = snapshot.kind == dev.syncr.core.NoteKind.CANVAS
        text.canvasMode = canvas
        if (canvas && canvasMode == null) canvasMode = CanvasMode(context)
        scene.load(NotesState(snapshot = snapshot, samples = page.samples))
        shiftInk()
        val title = NoteTitle.display(context, snapshot.title, snapshot.notebook, page.modifiedAtMs)
        text.show(snapshot, night, null, title, mac = mac?.takeIf { it.noteId == snapshot.noteId }, sketches = scene.sketchRooms())
        dry.show(scene.previews, night)
        if (held.isNotEmpty() && scene.releaseArrivedTransforms(held)) held = emptyMap()
        refit()
    }

    /**
     * Draws [source] of the canvas into [dest] (blank if no copy). One scale across width; a differently shaped destination is
     * stretched in y, like the pen mapping.
     */
    fun draw(canvas: Canvas, dest: RectF, source: CanvasRect, haveCopy: Boolean) {
        if (source.w <= 0.0 || source.h <= 0.0 || dest.width() <= 0f || dest.height() <= 0f) return
        canvas.save()
        canvas.clipRect(dest)
        val bare = !haveCopy || shown == null
        val mode = canvasMode.takeIf { shown?.snapshot?.kind == dev.syncr.core.NoteKind.CANVAS }
        if (bare) canvas.drawColor(PaperPalette.paper(night)) else if (mode == null) renderer.drawDesk(canvas, night)
        canvas.translate(dest.left, dest.top)
        val kx = dest.width() / source.w.toFloat()
        val stretch = dest.height() / source.h.toFloat() / kx
        if (abs(stretch - 1f) > 1e-3f) canvas.scale(1f, stretch)
        if (bare) { drawKeptBare(canvas, source, kx); canvas.restore(); return }
        frame.mapping = SheetMapping(kx, -source.x.toFloat() * kx, -source.y.toFloat() * kx)
        drawn.set(dest); drawnStretch = stretch
        frame.width = ceil(dest.width()).toInt(); frame.height = ceil(dest.height() / stretch).toInt()
        frame.density = density; frame.dark = night
        frame.background(shown?.snapshot)
        frame.columnPaper = if (mode == null) column else emptyList()
        frame.canvasMode = mode
        mode?.sync(scene, text.boxes(), text.version)
        renderer.draw(canvas, frame, overlay)
        selection.frame(frame.mapping)?.let { selectionPaint.draw(canvas, it, night) }
        canvas.restore()
    }

    /** No copy of the note: the pen's own kept strokes on blank paper, in the sheet's own units (no page is known to place them by). */
    private fun drawKeptBare(canvas: Canvas, source: CanvasRect, kx: Float) {
        if (kept.isEmpty()) return
        canvas.scale(kx, kx)
        canvas.translate(-source.x.toFloat(), -source.y.toFloat())
        dry.beginFrame()
        for (k in kept) if (!hidden(k.preview.id)) dry.draw(canvas, k.preview, IDENTITY, kx)
    }

    /** The view left the window: the dry-ink build stops. */
    fun release() { scope.cancel(); dry.cancel() }

    /** The view is in a window again (the pad and the trackpad swap): the dry ink is built afresh. */
    fun attach() {
        if (!scope.isActive) { scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate); dry.forgetPreviews(); show(shown, night, shownMac) }
    }
}

/** One of the pen's own finished strokes the pad draws until the copy holds it: [preview] as it was sent, and the wet layer's Ink stroke for it once handed over. */
internal class PadKeptInk(val preview: InkPreview, val dark: Boolean) {
    var stroke: Stroke? = null
}

/**
 * The phone's copy of the Mac pad's target note. Reads via [NotesRepository.peek] (never opens it in the editor), again when
 * the note's sequence changes.
 */
internal class PadNoteFeed(private val repo: NotesRepository) {
    private data class Stamp(val open: Boolean, val listed: Boolean, val sequence: Long, val modified: Long)
    /** What one read came to: [copy] null is "the phone has no such note". A failed read emits nothing, so the pad keeps what it has. */
    private class Read(val copy: NoteCopy?)

    /** The copy of each note [ids] names, current as sync changes it; null while the phone has none. Collect only while the pad is shown. */
    @OptIn(ExperimentalCoroutinesApi::class)
    fun follow(ids: Flow<String?>): Flow<NoteCopy?> = ids.distinctUntilChanged().flatMapLatest { id ->
        if (id == null) flowOf(null) else {
            var last: NoteCopy? = null
            repo.state.map { s ->
                val open = s.snapshot?.noteId == id
                val summary = s.notes.firstOrNull { it.id == id }
                Stamp(open, summary != null, if (open) s.snapshot!!.localSequence.toLong() else summary?.localSequence?.toLong() ?: -1L, summary?.modifiedAtMs ?: 0L)
            }.distinctUntilChanged().mapLatest { stamp ->
                if (!stamp.open && !stamp.listed) Read(null)
                else repo.peek(id, last?.takeIf { it.noteId == id }?.samples.orEmpty())?.let { Read(it) }
            }.filterNotNull().map { read -> read.copy.also { last = it } }
        }
    }
}
