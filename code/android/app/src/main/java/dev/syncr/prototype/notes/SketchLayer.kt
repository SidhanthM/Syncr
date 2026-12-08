package dev.syncr.prototype.notes

import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Path
import android.graphics.Typeface
import android.os.SystemClock
import android.text.Layout
import android.text.StaticLayout
import android.text.TextPaint
import dev.syncr.core.CompanionBody
import java.util.IdentityHashMap

/**
 * What the canvas shows of the companion's sketches besides their ink: the pen drawing one ([PlayingSketch]) with its
 * tip, and each sketch's caption under it, with the glyphs that replay and remove it (or stop it). Drawn in canvas units above
 * the dry ink and below the owner's pen. It asks for frames only while it plays; its clock stops while the owner's pen is busy.
 */
internal class SketchLayer(private val scene: CanvasScene, private val dry: DryInkLayer, private val accent: Int) {
    /** [stroke] is one of the sketch's own: while the pen is drawing it, the pen's caption is shown instead. */
    private class Caption(val id: String, val stroke: String, val text: String, val bounds: Bounds)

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
    private var boundsCache = IdentityHashMap<dev.syncr.core.SampleChannels, Bounds?>()

    /** The glyphs beside the captions last drawn, for a finger tap. */
    val controls = ArrayList<CardControl>()
    private val glyph = Paint(Paint.ANTI_ALIAS_FLAG)

    private val text = TextPaint(Paint.ANTI_ALIAS_FLAG).apply { textSize = CAPTION_SIZE; typeface = Typeface.SERIF }
    private var textDark: Boolean? = null
    private val layouts = HashMap<String, StaticLayout>()
    private val nib = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = accent }
    private val nibPath = Path()

    /** The room the new sketch being drawn takes. */
    fun room(): SketchRoom? = sketch?.room

    /** [stored] shifts plus, for the new sketch being drawn, how far its text has moved ([places] of the page as laid out now). */
    fun follow(stored: Map<String, Pt>, places: Map<String, Pt>): Map<String, Pt> {
        val playing = sketch
        val place = playing?.room?.let { places[it.id] }
        moved = if (place == null) 0f to 0f else (place.first - playing.anchor.first) to (place.second - playing.anchor.second)
        return if (moved == 0f to 0f) stored else stored + ids.keys.filter { it !in stored }.associateWith { moved }
    }

    /** Whether [id] is a stroke the pen is drawing (its dry ink is kept though the note does not list it yet). */
    fun holds(id: String) = id in ids

    /** A replayed stroke the pen has not drawn again yet. */
    fun hidden(id: String): Boolean {
        if (still || sketch?.replayOf == null) return false
        return (ids[id] ?: return false) >= playback.drawn
    }

    /** False when [next] is what is already playing, so a recomposition redraws nothing. */
    fun play(next: PlayingSketch?): Boolean {
        if (next === sketch) return false
        if (next == null || next.key != sketch?.key || next.strokes.size < playback.drawn) { playback = PenPlayback(); lastFrame = 0L; told = false }
        sketch = next
        ids = next?.strokes?.withIndex()?.associate { it.value.ink.id to it.index }.orEmpty()
        return true
    }

    /** The note changed: where its stored sketches are, and so their captions. */
    fun show(note: dev.syncr.core.NoteSnapshot?) {
        stored = note?.companionItems.orEmpty().mapNotNull { item -> (item.body as? CompanionBody.Sketch)?.takeIf { !item.tombstone }?.let { item.id to it } }
        if (stored.isEmpty()) { captions = emptyList(); boundsCache.clear(); return }
        val byId = scene.previews.associateBy { it.id }
        val used = IdentityHashMap<dev.syncr.core.SampleChannels, Bounds?>()
        captions = stored.mapNotNull { (id, body) ->
            var box: Bounds? = null
            for (part in body.parts) for (stroke in part.strokes) {
                val ink = byId[stroke]?.takeIf { !scene.isHidden(stroke) } ?: continue
                val local = (boundsCache[ink.channels] ?: StrokeBounds.of(ink.channels, brushWidth(ink.brush)))?.also { used[ink.channels] = it } ?: continue
                box = union(box, local, scene.canvasTransformOf(stroke, ink.sheetId))
            }
            // A sketch with none of its strokes left shows nothing.
            box?.let { Caption(id, body.parts.first().strokes.first(), body.steps.lastOrNull { s -> s.caption.isNotBlank() }?.caption ?: "Sketch", it) }
        }
        boundsCache = used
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
        if (dark != textDark) { textDark = dark; text.color = TextPainter(dark).colour(Tok.MUTED); glyph.color = TextPainter(dark).colour(Tok.INK) }
        for (c in captions) if (playing == null || (c.id != playing.replayOf && c.stroke !in ids)) caption(canvas, c.id, c.text, c.bounds, drawing = false)
        if (playing == null) return

        val now = SystemClock.uptimeMillis()
        // A gap (the pen, the app in the background) is not made up for: the hand goes on from where it stopped.
        if (!reduced && !penBusy && lastFrame != 0L) playback.advance(playing.strokes, (now - lastFrame).coerceAtMost(MAX_FRAME_MS).toFloat())
        lastFrame = if (penBusy) 0L else now

        if (!reduced) {
            if (playing.replayOf == null) for (k in 0 until minOf(playback.drawn, playing.strokes.size)) playing.strokes[k].ink.let { dry.draw(canvas, it, scene.canvasTransformOf(it.id, it.sheetId), scale) }
            playback.partial(playing.strokes)?.let { dry.drawLive(canvas, it.channels, it.brush, scale, scene.canvasTransformOf(it.id, it.sheetId)) }
        }
        val anchor = (playing.anchor.first + moved.first) to (playing.anchor.second + moved.second)
        val under = playing.bounds?.let { Bounds(it.left + moved.first, it.top + moved.second, it.right + moved.first, it.bottom + moved.second) }
            ?: captions.firstOrNull { it.id == playing.replayOf }?.bounds
        val line = if (reduced) null else playback.caption(playing)
        // A live sketch always has a line, with the glyph that stops it.
        caption(canvas, playing.replayOf ?: playing.key, line?.takeIf { it.isNotBlank() } ?: "Sketching",
            under ?: Bounds(anchor.first, anchor.second, anchor.first + CAPTION_WIDTH, anchor.second + 40f), drawing = playing.replayOf == null)

        if (!reduced || !playing.complete) {
            val tip = if (reduced) anchor else playback.tip(playing.strokes, anchor) { ink, i ->
                transformedPoint(ink.channels.x[i], ink.channels.y[i], scene.canvasTransformOf(ink.id, ink.sheetId))
            }
            pen(canvas, tip, density / scale)
        }

        val finished = playback.finished(playing, reduced)
        if (finished) {
            if (!told) { told = true; played(playing.key) }
        } else if (!reduced && (penBusy || playback.drawn < playing.strokes.size)) frame()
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

    private fun caption(canvas: Canvas, id: String, words: String, under: Bounds, drawing: Boolean) {
        // The glyphs stand at the words' two ends, inside the caption's width.
        val width = maxOf(under.width, CAPTION_WIDTH)
        val room = width - 2 * CardControl.PITCH
        val layout = layouts.getOrPut("$room $words") {
            if (layouts.size > 64) layouts.clear()
            StaticLayout.Builder.obtain(words, 0, words.length, text, room.toInt()).setAlignment(Layout.Alignment.ALIGN_CENTER).build()
        }
        val left = (under.left + under.right) / 2 - width / 2
        val top = under.bottom + CAPTION_GAP
        canvas.save()
        canvas.translate(left + CardControl.PITCH, top)
        layout.draw(canvas)
        canvas.restore()
        var l = room; var r = 0f
        for (i in 0 until layout.lineCount) { l = minOf(l, layout.getLineLeft(i)); r = maxOf(r, layout.getLineRight(i)) }
        val y = top + CAPTION_SIZE * 0.6f
        val first = left + CardControl.PITCH + l - CardControl.PITCH / 2
        val last = left + CardControl.PITCH + r + CardControl.PITCH / 2
        for (control in if (drawing) listOf(CardControl(id, CardAction.STOP, last, y))
            else listOf(CardControl(id, CardAction.REPLAY, first, y), CardControl(id, CardAction.REMOVE, last, y))) {
            controls += control
            drawGlyph(canvas, control.art, control.x, control.y, CardControl.SIZE, glyph)
        }
    }

    private fun union(box: Bounds?, local: Bounds, affine: dev.syncr.core.Affine): Bounds {
        val (ax, ay) = transformedPoint(local.left, local.top, affine)
        val (bx, by) = transformedPoint(local.right, local.bottom, affine)
        val next = Bounds(minOf(ax, bx), minOf(ay, by), maxOf(ax, bx), maxOf(ay, by))
        return if (box == null) next else Bounds(minOf(box.left, next.left), minOf(box.top, next.top), maxOf(box.right, next.right), maxOf(box.bottom, next.bottom))
    }

    private companion object {
        const val CAPTION_SIZE = 50f
        /** Wide enough that the core's longest caption is two lines, which the room kept under a sketch holds. */
        const val CAPTION_WIDTH = 1300f
        const val CAPTION_GAP = 12f
        const val MAX_FRAME_MS = 50L
    }
}
