package dev.syncr.prototype.tablet

import android.content.Context
import android.graphics.Canvas
import android.graphics.RectF
import dev.syncr.prototype.canvas.CanvasMode
import dev.syncr.prototype.link.CanvasRect
import dev.syncr.prototype.notes.CanvasScene
import dev.syncr.prototype.notes.DryInkLayer
import dev.syncr.prototype.notes.IDENTITY
import dev.syncr.prototype.notes.MacLayout
import dev.syncr.prototype.notes.InkPreview
import dev.syncr.prototype.notes.NoteCopy
import dev.syncr.prototype.notes.NoteFrame
import dev.syncr.prototype.notes.NoteLayout
import dev.syncr.prototype.notes.NoteOverlay
import dev.syncr.prototype.notes.NoteRenderer
import dev.syncr.prototype.notes.NotesRepository
import dev.syncr.prototype.notes.NotesState
import dev.syncr.prototype.notes.PageSpot
import dev.syncr.prototype.notes.PageSpots
import dev.syncr.prototype.notes.PageViewSettings
import dev.syncr.prototype.notes.PagedGeometry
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
 * The pad's native note (native pad v1 N.2): a rectangle of the note drawn from the phone's own copy by the notes screen's own
 * [NoteRenderer], with its own scene, text and dry-ink caches. It draws only; it edits nothing and takes no input. The Mac still owns
 * the note and the view: the caller says which rectangle (the Mac's pen frame, or its view) and which sheet it is relative to.
 *
 * [invalidate] is called on the main thread whenever something that is drawn became ready (the text scene, dry ink).
 *
 * The pen's own finished strokes that the copy does not hold yet ([setKept]) are drawn with the note as the notes screen draws a
 * stroke it has just handed to its repository (`CanvasScene.handOffStroke`), and a copy stroke [hidden] says the pad's wet layer
 * still shows is left out.
 */
internal class PadNoteLayer(private val context: Context, private val invalidate: () -> Unit, private val hidden: (String) -> Boolean = { false }) {
    private var scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val scene = CanvasScene()
    private val text = TextLayer(invalidate = invalidate, onExtent = { invalidate() }).apply { reduced = true } // no page-change dissolve on a pad
    private val dry = DryInkLayer(scope = { scope }, isHandedOff = scene::hasStrokeHandoff, invalidate = invalidate)
    private val renderer = NoteRenderer(scene, text, dry, requestFrame = invalidate)
    private val frame = NoteFrame()
    private val density = context.resources.displayMetrics.density
    private val column = PagedGeometry().paper
    private var canvasMode: CanvasMode? = null

    private var shown: NoteCopy? = null
    private var shownMac: MacLayout? = null
    private var spots = emptyList<PageSpot>()
    private var spotsKey: Pair<Any, Any>? = null
    private var layout = NoteLayout.of(null, emptyList())
    /** The pen's own strokes the pad draws until the copy holds them. */
    private var kept = emptyList<PadKeptInk>()
    private val overlay = object : NoteOverlay {
        override fun hidden(id: String): Boolean = this@PadNoteLayer.hidden(id)
    }

    /** The theme the pad shows the note in (the phone's, decision 42). */
    var night = true
        private set
    /** Whether ink and text are the dark theme's colours: the theme's, unless the page has its own paper colour. */
    var contentDark = true
        private set

    /** The note this layer holds a copy of, or null. */
    val noteId: String? get() = shown?.noteId

    /** Where sheet [sheetId] of note [noteId] starts in its own canvas units, from the copy; zero with no copy of it. */
    fun sheetOrigin(noteId: String, sheetId: String): Pair<Float, Float> =
        shown?.takeIf { it.noteId == noteId }?.snapshot?.sheets?.firstOrNull { it.id == sheetId }?.let { it.originX to it.originY } ?: (0f to 0f)

    /**
     * Main thread. The pen's own finished strokes to draw with the note, oldest first: each is handed to the scene as the notes screen
     * hands off a stroke, with the wet layer's own Ink stroke as its dry ink when it has one. Call again after every [show].
     */
    fun setKept(next: List<PadKeptInk>) {
        kept = next
        val handed = scene.strokeHandoffs
        if (next.size == handed.size && next.indices.all { next[it].preview.id == handed[it].id }) return
        scene.clearHandoffs()
        for (k in next) {
            scene.handOffStroke(k.preview)
            val ink = k.stroke
            if (ink != null && k.dark == contentDark) dry.adoptWetStroke(k.preview, k.dark, ink)
        }
        invalidate()
    }

    /**
     * Main thread. The IDs of the shown strokes (the copy's, and the pen's own kept ones) the eraser's sweep from [from] to [to] touches,
     * in the units [draw] places the note in. This is the notes screen's own eraser rule, which is the Mac's: within the eraser's radius
     * of the stroke's edge (radius plus half the brush width from its line).
     */
    fun sweep(from: Pair<Float, Float>, to: Pair<Float, Float>): List<String> = scene.strokesSwept(from, to, emptySet())

    /** Where sheet [sheetId] sits on the paper, which [draw] adds to the Mac's canvas units; zero with no copy. */
    fun placeOf(sheetId: String?): Pair<Float, Float> = if (shown == null || sheetId == null) (0f to 0f) else layout.placement[sheetId] ?: (0f to 0f)

    /**
     * Main thread. Takes [copy] (null: none) in the theme [night]; the scene, the text and the dry ink catch up on their own threads.
     * [mac] is where the Mac put the text lines and cards of the sheet it shows: the text is set by it where the copy's words are the Mac's,
     * and laid out as the notes screen does elsewhere (and wholly, until a layout comes).
     */
    fun show(copy: NoteCopy?, night: Boolean, mac: MacLayout? = shownMac) {
        this.night = night
        shownMac = mac
        val snapshot = copy?.snapshot
        if (snapshot?.noteId != scene.noteId) { scene.clearHandoffs(); dry.clearHandoffInk() }
        shown = copy
        if (snapshot == null) {
            spots = emptyList(); spotsKey = null; layout = NoteLayout.of(null, spots); contentDark = night
            scene.load(NotesState()); text.show(null, night); dry.show(emptyList(), night)
            return
        }
        val key = snapshot.kind to snapshot.pages
        if (key != spotsKey) { spots = PageSpots.of(snapshot, PageViewSettings()); spotsKey = key }
        layout = NoteLayout.of(snapshot, spots)
        scene.placement = layout.placement
        contentDark = NoteLayout.contentDark(spots, night)
        val canvas = snapshot.kind == dev.syncr.core.NoteKind.CANVAS
        text.canvasMode = canvas
        if (canvas && canvasMode == null) canvasMode = CanvasMode(context)
        scene.load(NotesState(snapshot = snapshot, samples = copy.samples))
        text.paper = layout.paper
        val title = NoteLayout.titleDisplay(context, snapshot.title, snapshot.notebook, copy.modifiedAtMs)
        text.show(snapshot, contentDark, null, title, layout.textOffsets, mac?.takeIf { it.noteId == snapshot.noteId })
        dry.show(scene.previews, contentDark)
    }

    /**
     * Draws [source], a rectangle of sheet [sheetId]'s canvas, into [dest] on [canvas]. With no copy ([haveCopy] false) it is blank
     * paper. The mapping is one scale across the width; a destination of another shape (the whole Mac view on the pad's fixed shape)
     * is stretched in y, as the pen's own mapping stretches it.
     */
    fun draw(canvas: Canvas, dest: RectF, source: CanvasRect, sheetId: String?, haveCopy: Boolean) {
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
        val place = layout.placement[sheetId] ?: (0f to 0f)
        frame.mapping = SheetMapping(kx, -(source.x.toFloat() + place.first) * kx, -(source.y.toFloat() + place.second) * kx)
        frame.width = ceil(dest.width()).toInt(); frame.height = ceil(dest.height() / stretch).toInt()
        frame.density = density; frame.dark = night
        frame.spots = spots; frame.textOffset = layout.textOffset
        frame.columnPaper = if (mode == null && spots.isEmpty()) column else emptyList()
        frame.canvasMode = mode
        mode?.sync(scene, text.boxes(), text.version)
        renderer.draw(canvas, frame, overlay)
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
 * The phone's copy of the note the Mac's pad targets, kept current for the pad (native pad v1 N.2). It reads through
 * [NotesRepository.peek], so it never opens the note in the notes screen's editor, and reads again whenever the note's sequence in the
 * phone's library (or the open note's own) changes, which is when sync applied something.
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
