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
 * tips, the line under the passage being sketched, and each stored sketch's caption with the glyphs that replay and remove it.
 * Stop and Change… are on the screen's plan strip, at [slot]. Drawn in canvas units above
 * the dry ink and below the owner's pen. It asks for frames only while it plays; its clock stops while the owner's pen is busy.
 */
internal class SketchLayer(private val scene: CanvasScene, private val dry: DryInkLayer, private val accent: Int,
    private val debuggable: Boolean) {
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
    /** The text column of a page; a canvas has none. */
    private var column: ClosedFloatingPointRange<Float>? = null
    private var boundsCache = IdentityHashMap<dev.syncr.core.SampleChannels, Bounds?>()

    /** Where the plan strip of a new sketch stands, as last drawn: under the passage, then under the drawing. */
    var slot: Pt? = null
        private set
    private val rule = Paint().apply { color = accent; alpha = 180 }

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

    /** A parametric sketch being replayed: its static render in NoteRenderer is hidden while the pen draws it. */
    fun isReplaying(sketchId: String): Boolean = !still && sketch?.replayOf == sketchId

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
        captions = scene.sketches.map { s ->
            val place = scene.sketchPlaceOf(s)
            val dx = place.first
            val dy = place.second
            val box = Bounds(s.bounds.left + dx, s.bounds.top + dy, s.bounds.right + dx, s.bounds.bottom + dy)
            val text = s.captions.lastOrNull { it.isNotBlank() } ?: "Sketch"
            Caption(s.id, s.id, text, box)
        }
    }

    /**
     * Draws the captions and the pen. [penBusy] stops the playing clock and its frames: the owner's ink comes first.
     * [played] is told once, when the whole item has been played.
     */
    fun draw(canvas: Canvas, scale: Float, noteId: String?, dark: Boolean, density: Float, penBusy: Boolean, reduced: Boolean,
        frame: () -> Unit, played: (String) -> Unit) {
        controls.clear()
        slot = null
        still = reduced
        val playing = sketch?.takeIf { it.noteId == noteId }
        if (playing == null && captions.isEmpty()) return
        if (dark != textDark) { textDark = dark; text.color = TextPainter(dark).colour(Tok.MUTED); glyph.color = TextPainter(dark).colour(Tok.INK) }
        for (c in captions) if (playing == null || (c.id != playing.replayOf && c.stroke !in ids)) caption(canvas, c.id, c.text, c.bounds, drawing = false)
        if (playing == null) return

        val now = SystemClock.uptimeMillis()
        // A gap (the pen, the app in the background) is not made up for: the hand goes on from where it stopped.
        val stopped = penBusy || playing.held
        val step = if (!reduced && !stopped && lastFrame != 0L) (now - lastFrame).coerceAtMost(MAX_FRAME_MS) else 0L
        if (!reduced) playback.advance(playing.strokes, step.toFloat(), playing.held)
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
        // A new sketch shows only its own step captions (the strip says the rest); a replay always has a line for its glyphs.
        val live = playing.replayOf == null
        val words = line?.takeIf { it.isNotBlank() } ?: "Sketching".takeUnless { live }
        if (words != null) caption(canvas, playing.replayOf ?: playing.key, words,
            under ?: Bounds(anchor.first, anchor.second, anchor.first + CAPTION_WIDTH, anchor.second + 40f), drawing = live)

        var ruling = false
        if (live) {
            val x = playing.slot.first + playOffset.first
            val y = playing.slot.second + playOffset.second
            slot = x to maxOf(y, under?.let { it.bottom + CAPTION_ROOM } ?: y)
            val asked = playing.askedNanos
            if (playing.underline > 0f && !playing.refused && asked != null) {
                val drawn = if (reduced) 1f else ((System.nanoTime() - asked) / 1e9f / UNDERLINE_S).coerceIn(0f, 1f)
                rule.strokeWidth = 1.5f * density / scale
                canvas.drawLine(x, y, x + playing.underline * drawn, y, rule)
                ruling = drawn < 1f
            }
        }

        if (!reduced || !playing.complete) {
            val tips = if (reduced) listOf(anchor) else playback.tips(playing.strokes, anchor, playing.complete) { ink, i ->
                transformedPoint(ink.channels.x[i], ink.channels.y[i], playTransform(ink))
            }
            for (tip in tips) pen(canvas, tip, density / scale)
        }

        val finished = !playing.held && playback.finished(playing, reduced)
        if (finished) {
            if (!told) {
                told = true
                val asked = playing.askedNanos
                if (debuggable && asked != null) Log.i("SyncrAsk",
                    "sketch pen_done ms=${(System.nanoTime() - asked) / 1_000_000} strokes=${playing.strokes.size} pens=${playback.pens}")
                played(playing.key)
            }
        } else if (!reduced && !playing.held && (penBusy || !playback.allDone(playing.strokes))) frame()
        else if (ruling) frame()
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
        val left = captionLeft(under, width, column)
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
        for (control in if (drawing) emptyList()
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
        const val CAPTION_SIZE = 44f
        /** The text column's, as on the Mac: the core's longest caption is then two lines, which the room kept under a sketch holds. */
        const val CAPTION_WIDTH = 1400f
        const val CAPTION_GAP = 28f
        const val MAX_FRAME_MS = 50L
        const val UNDERLINE_S = 1f
    }
}
