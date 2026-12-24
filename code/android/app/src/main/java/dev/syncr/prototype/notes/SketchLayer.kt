package dev.syncr.prototype.notes

import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Path
import android.graphics.Typeface
import android.os.SystemClock
import android.util.Log
import android.text.Layout
import android.text.StaticLayout
import android.text.TextPaint
import dev.syncr.core.CompanionBody
import dev.syncr.core.NoteKind
import java.util.IdentityHashMap

/**
 * What the canvas shows of the companion's sketches besides their ink: the pens drawing one ([PlayingSketch]) with their
 * tips, the line under the passage being sketched, and, for a drawing without words, its caption and row of buttons.
 * Its Stop stands under it. Drawn in canvas units above
 * the dry ink and below the owner's pen. It asks for frames only while it plays; its clock stops while the owner's pen is busy.
 */
internal class SketchLayer(private val scene: CanvasScene, private val dry: DryInkLayer, private val accent: Int,
    private val debuggable: Boolean) {
    private class Caption(val id: String, val anchorId: String, val text: String, val bounds: Bounds,
        /** Where its column starts: the row and the folded line stand there. */
        val left: Float, val pinned: Boolean, val ink: List<InkPreview>, val gone: Boolean)

    private var sketch: PlayingSketch? = null
    private var playback = PenPlayback()
    /** The playing strokes' IDs and their order. */
    private var ids = emptyMap<String, Int>()
    private var still = false
    /** How far the new sketch being drawn has moved with its text since it was asked for. */
    private var moved: Pt = 0f to 0f
    private var lastFrame = 0L
    private var told = false
    private var stored = emptyList<Pair<String, CompanionBody.Sketch>>()
    private var captions = emptyList<Caption>()
    /** The text column of a page; a canvas has none. */
    private var column: ClosedFloatingPointRange<Float>? = null
    private var boundsCache = IdentityHashMap<dev.syncr.core.SampleChannels, Bounds?>()


    /** The buttons under the drawings last drawn, for a finger tap. */
    val controls = ArrayList<CardControl>()
    /** The answers whose buttons show now; null: all of them. */
    var rows: Set<String>? = null
    var folded = emptySet<String>()
    /** The anchors of drawings under words: the words' card has their row, and they have no caption. */
    var joined = emptySet<String>()
    /** The drawings folded away: not drawn. */
    var hiddenDrawings = emptySet<String>()
    private val rich = RichText(AndroidShaper())
    private var painter = TextPainter(false)
    private val built = HashMap<String, RichResult>()

    private val text = TextPaint(Paint.ANTI_ALIAS_FLAG).apply { textSize = CAPTION_SIZE; typeface = Typeface.SERIF }
    private var textDark: Boolean? = null
    private val layouts = HashMap<String, StaticLayout>()
    private val nib = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = accent }
    private val nibPath = Path()

    val playingSketch get() = sketch

    /** The room the new sketch being drawn takes. */
    fun room(): SketchRoom? = sketch?.takeUnless { it.waits }?.room

    /** A sketch being replayed, or folded away: its static render in NoteRenderer is hidden. */
    fun isHidden(sketchId: String): Boolean = sketchId in hiddenDrawings || (!still && sketch?.replayOf == sketchId)

    fun captionOf(id: String): String? = captions.firstOrNull { it.id == id }?.text

    /** The drawing without words at a canvas point, its caption counted. */
    fun answerAt(x: Float, y: Float): String? = captions.firstOrNull {
        it.anchorId !in joined && it.id !in hiddenDrawings && x >= it.bounds.left && x <= it.bounds.right && y >= it.bounds.top && y <= it.bounds.bottom + CAPTION_ROOM
    }?.id

    /** Updates live offset for a new sketch being drawn as text moves above it. */
    fun follow(places: Map<String, Pt>) {
        val playing = sketch
        val place = playing?.room?.let { places[it.id] }
        moved = if (place == null) 0f to 0f else (place.first - playing.anchor.first) to (place.second - playing.anchor.second)
    }

    /** Whether [id] is a stroke the pen is drawing. */
    fun holds(id: String) = id in ids

    /** Legacy stroke-level hiding: parametric sketches hide whole via [isReplaying]. */
    fun hidden(@Suppress("UNUSED_PARAMETER") id: String): Boolean = false

    /** False when [next] is what is already playing, so a recomposition redraws nothing. */
    fun play(next: PlayingSketch?): Boolean {
        if (next === sketch) return false
        if (next == null || next.key != sketch?.key || next.strokes.size < playback.seen) { playback = PenPlayback(); lastFrame = 0L; told = false }
        sketch = next
        ids = next?.strokes?.withIndex()?.associate { it.value.ink.id to it.index }.orEmpty()
        return true
    }

    /** The note or text layout changed: rebuild caption boxes directly from [scene.sketches]. */
    fun show(note: dev.syncr.core.NoteSnapshot?) {
        stored = note?.companionItems.orEmpty().mapNotNull { item -> (item.body as? CompanionBody.Sketch)?.takeIf { !item.tombstone }?.let { item.id to it } }
        column = (MacMetrics.TEXT_X..LegacyPage.PHONE_COLUMN - MacMetrics.TEXT_X).takeIf { note?.kind != NoteKind.CANVAS }
        if (scene.sketches.isEmpty()) { captions = emptyList(); boundsCache.clear(); return }
        val lost = note?.companionItems.orEmpty().filter { ((it.body as? CompanionBody.Anchor)?.target as? dev.syncr.core.AnchorTarget.Text)?.detached == true }
            .mapTo(HashSet()) { it.id }
        captions = scene.sketches.map { s ->
            val place = scene.sketchPlaceOf(s)
            val dx = place.first
            val dy = place.second
            val box = Bounds(s.bounds.left + dx, s.bounds.top + dy, s.bounds.right + dx, s.bounds.bottom + dy)
            val text = s.captions.lastOrNull { it.isNotBlank() } ?: "Sketch"
            Caption(s.id, s.anchorId, text, box, if (s.pinned) box.left else dx, s.pinned, s.strokes, s.anchorId in lost)
        }
    }

    /**
     * Draws the captions and the pen. [penBusy] stops the playing clock and its frames: the owner's ink comes first.
     * [played] is told once, when the whole item has been played.
     */
    fun draw(canvas: Canvas, scale: Float, noteId: String?, dark: Boolean, density: Float, penBusy: Boolean, reduced: Boolean,
        frame: () -> Unit, played: (String) -> Unit) {
        controls.clear()
        still = reduced
        val playing = sketch?.takeIf { it.noteId == noteId }
        if (playing == null && captions.isEmpty()) return
        if (dark != textDark) { textDark = dark; painter = TextPainter(dark); text.color = painter.colour(Tok.MUTED) }
        for (c in captions) if (c.anchorId !in joined && c.id != playing?.replayOf && c.id !in ids) under(canvas, c)
        // Words come first: nothing of the drawing shows until the last of them.
        if (playing == null || playing.waits) { lastFrame = 0L; return }

        val now = SystemClock.uptimeMillis()
        // A gap (the pen, the app in the background) is not made up for: the hand goes on from where it stopped.
        val stopped = penBusy
        val step = if (!reduced && !stopped && lastFrame != 0L) (now - lastFrame).coerceAtMost(MAX_FRAME_MS) else 0L
        if (!reduced) playback.advance(playing.strokes, step.toFloat(), false)
        lastFrame = if (stopped) 0L else now

        val playOffset = if (playing.replayOf != null) {
            scene.sketches.firstOrNull { it.id == playing.replayOf }?.let(scene::sketchPlaceOf) ?: (0f to 0f)
        } else moved
        fun playTransform(ink: InkPreview): dev.syncr.core.Affine {
            return translation(playOffset.first.toDouble(), playOffset.second.toDouble())
        }
        if (!reduced) {
            playing.strokes.forEachIndexed { k, s -> if (playback.done(playing.strokes, k)) dry.draw(canvas, s.ink, playTransform(s.ink), scale) }
            for (part in playback.partials(playing.strokes)) dry.drawLive(canvas, part.channels, part.brush, scale, playTransform(part))
        }
        val anchor = (playing.anchor.first + playOffset.first) to (playing.anchor.second + playOffset.second)
        val under = playing.bounds?.let { Bounds(it.left + playOffset.first, it.top + playOffset.second, it.right + playOffset.first, it.bottom + playOffset.second) }
            ?: captions.firstOrNull { it.id == playing.replayOf }?.bounds
        val line = if (reduced) null else playback.caption(playing)
        // A new sketch shows only its own step captions (the strip says the rest); one under words shows none.
        val live = playing.replayOf == null
        val words = line?.takeIf { it.isNotBlank() && playing.room?.answer == null && captions.none { c -> c.id == playing.replayOf && c.anchorId in joined } }
        if (words != null) caption(canvas, words, under ?: Bounds(anchor.first, anchor.second, anchor.first + CAPTION_WIDTH, anchor.second + 40f))

        // The words of a drawing that stands under them carry its Stop.
        if (live && !playing.storing && playing.room?.answer == null) {
            val left = under?.left ?: playing.marked?.left ?: anchor.first
            val top = (under?.bottom ?: ((playing.marked?.bottom ?: anchor.second) + WaitView.ROOM)) + CAPTION_ROOM
            val row = built.getOrPut("stop ${playing.key}") { rich.row(playing.key, listOf(CardAction.STOP), 0f, 0f, true) }
            canvas.save()
            canvas.translate(left, top)
            row.prims.forEach { painter.draw(canvas, it) }
            canvas.restore()
            controls += row.controls.map { it.moved(left, top) }
        }

        if (playing.strokes.isNotEmpty() && (!reduced || !playing.complete)) {
            val tips = if (reduced) listOf(anchor) else playback.tips(playing.strokes, anchor, playing.complete) { ink, i ->
                transformedPoint(ink.channels.x[i], ink.channels.y[i], playTransform(ink))
            }
            for (tip in tips) pen(canvas, tip, density / scale)
        }

        val finished = playback.finished(playing, reduced)
        if (finished) {
            if (!told) {
                told = true
                val asked = playing.askedNanos
                if (debuggable && asked != null) Log.i("SyncrAsk",
                    "sketch pen_done ms=${(System.nanoTime() - asked) / 1_000_000} strokes=${playing.strokes.size} pens=${playback.pens}")
                played(playing.key)
            }
        } else if (!reduced && (penBusy || !playback.allDone(playing.strokes))) frame()
    }

    /** A small nib whose point is at [at]; [dp] is one dp in canvas units. */
    private fun pen(canvas: Canvas, at: Pt, dp: Float) {
        val (x, y) = at
        nibPath.rewind()
        nibPath.moveTo(x, y)
        nibPath.lineTo(x + 9 * dp, y - 5 * dp)
        nibPath.lineTo(x + 18 * dp, y - 18 * dp)
        nibPath.lineTo(x + 5 * dp, y - 9 * dp)
        nibPath.close()
        canvas.drawPath(nibPath, nib)
    }

    /** What stands under a drawing without words: its caption and row, or the one line it folded to. */
    private fun under(canvas: Canvas, c: Caption) {
        val away = c.id in folded
        val shown = c.gone || rows?.contains(c.id) != false
        val width = maxOf(c.bounds.width, CAPTION_WIDTH)
        // On handwriting only the caption folds; the marks stay.
        val top = if (away && !c.pinned) c.bounds.top else c.bounds.bottom + if (away) 0f else CAPTION_ROOM
        if (!away) caption(canvas, c.text, c.bounds)
        val row = built.getOrPut("${c.id} $away $shown ${c.gone} ${c.text} $width") {
            if (built.size > 128) built.clear()
            // Folded on handwriting, the marks themselves stay: no small drawing.
            if (away) rich.foldedLine(c.id, c.text, 0f, 0f, width, if (c.pinned) emptyList() else c.ink)
            else rich.row(c.id, listOf(CardAction.REPLY, CardAction.FOLD, CardAction.DISMISS), 0f, 0f, shown, said = "Drawing: ${c.text}", why = WORDS_GONE.takeIf { c.gone }, width = width)
        }
        canvas.save()
        canvas.translate(c.left, top)
        row.prims.forEach { painter.draw(canvas, it) }
        canvas.restore()
        controls += row.controls.map { it.moved(c.left, top) }
    }

    private fun caption(canvas: Canvas, words: String, under: Bounds) {
        val width = maxOf(under.width, CAPTION_WIDTH)
        val layout = layouts.getOrPut("$width $words") {
            if (layouts.size > 64) layouts.clear()
            StaticLayout.Builder.obtain(words, 0, words.length, text, width.toInt()).setAlignment(Layout.Alignment.ALIGN_CENTER).build()
        }
        canvas.save()
        canvas.translate(captionLeft(under, width, column), under.bottom + CAPTION_GAP)
        layout.draw(canvas)
        canvas.restore()
    }

    private fun union(box: Bounds?, local: Bounds, affine: dev.syncr.core.Affine): Bounds {
        val (ax, ay) = transformedPoint(local.left, local.top, affine)
        val (bx, by) = transformedPoint(local.right, local.bottom, affine)
        val next = Bounds(minOf(ax, bx), minOf(ay, by), maxOf(ax, bx), maxOf(ay, by))
        return if (box == null) next else Bounds(minOf(box.left, next.left), minOf(box.top, next.top), maxOf(box.right, next.right), maxOf(box.bottom, next.bottom))
    }

    private companion object {
        const val CAPTION_SIZE = 44f
        /** The text column's, as on the Mac: the core's longest caption is then two lines, which the room kept under a sketch holds. */
        const val CAPTION_WIDTH = 1400f
        const val CAPTION_GAP = 28f
        const val MAX_FRAME_MS = 50L
    }
}
