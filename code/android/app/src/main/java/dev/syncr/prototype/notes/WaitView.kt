package dev.syncr.prototype.notes

import android.content.Context
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Path
import android.graphics.Typeface
import android.os.SystemClock
import android.view.View
import dev.syncr.core.SketchRect
import dev.syncr.core.WaitInput
import dev.syncr.core.WaitPenInput
import dev.syncr.core.WaitPoint
import dev.syncr.core.WaitWords
import dev.syncr.core.waitPen
import dev.syncr.core.waitWords

/**
 * What Syncr is waiting on, in the page's own units. [asked] are boxes round what was asked about, [x] and [y] where the
 * line starts on its baseline: where the answer's first letter or stroke will stand.
 */
internal data class Wait(val key: String, val asked: List<SketchRect>, val handwriting: Boolean, val x: Float, val y: Float,
    val width: Float, val decision: String? = null, val byItself: Boolean = false, val afterEquals: Boolean = false) {
    fun words(): WaitWords = waitWords(WaitInput(handwriting, byItself, afterEquals, false, decision, MAX_CHARS))

    private companion object {
        const val MAX_CHARS = 34u
    }
}

/**
 * The waiting line: words, and the core's pen going on in loops beside them. A small view of its own over the page, so a
 * frame redraws this and not the note. The clock stops while the owner's pen is down or nothing is shown; with Reduce
 * Motion there are only the words and a still pencil.
 */
internal class WaitView(context: Context, private val mapping: () -> SheetMapping?, private val penBusy: () -> Boolean) : View(context) {
    private var wait: Wait? = null
    private var shown: WaitWords? = null
    private var before = ""
    private var seconds = 0f
    private var wordsSince = 0f
    private var beforeSince = 0f
    private var last = 0L
    private var answerAt: Float? = null
    var still = false
    var ink = 0
    var accent = 0
    var paper = 0

    private val text = Paint(Paint.ANTI_ALIAS_FLAG).apply { typeface = Typeface.SANS_SERIF; textSize = TEXT }
    private val line = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; strokeCap = Paint.Cap.ROUND; strokeJoin = Paint.Join.ROUND }
    private val fill = Paint(Paint.ANTI_ALIAS_FLAG)
    private val path = Path()

    init {
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_YES
        accessibilityLiveRegion = ACCESSIBILITY_LIVE_REGION_POLITE
    }

    fun show(next: Wait?) {
        if (next == wait) return
        val words = next?.words()
        if (next == null || next.key != wait?.key) { seconds = 0f; wordsSince = 0f; beforeSince = 0f; before = ""; last = 0L; answerAt = null }
        else if (words?.shown != shown?.shown) { before = shown?.shown.orEmpty(); beforeSince = wordsSince; wordsSince = seconds }
        wait = next
        shown = words
        contentDescription = words?.spoken
        visibility = if (next == null) GONE else VISIBLE
        invalidate()
    }

    /** The answer's first words are in hand: the pen's line runs into them. */
    fun arrive() { answerAt = seconds; invalidate() }

    override fun onDraw(canvas: Canvas) {
        val w = wait ?: return
        val words = shown ?: return
        val m = mapping() ?: return
        val now = SystemClock.uptimeMillis()
        // A gap (the pen, the app in the background) is not made up for: the hand goes on from where it stopped.
        val held = penBusy()
        if (!still && !held && last != 0L) seconds += (now - last).coerceAtMost(MAX_FRAME_MS) / 1000f
        last = if (held) 0L else now

        // The core draws in points at 100 % zoom; the page is in units.
        val frame = waitPen(WaitPenInput(t = seconds, asked = w.asked.map { SketchRect(it.x / PT, it.y / PT, it.width / PT, it.height / PT) },
            handwriting = w.handwriting, x = w.x / PT, y = w.y / PT, width = w.width / PT, wordsWidth = text.measureText(words.shown) / PT,
            wordsSince = wordsSince, beforeWidth = text.measureText(before) / PT, beforeSince = beforeSince, answerAt = answerAt, still = still))

        canvas.save()
        canvas.translate(m.tx, m.ty)
        canvas.scale(m.scale, m.scale)
        // Over handwriting the words take no room of their own: they sit on a patch of the page.
        if (w.handwriting) {
            fill.color = paper
            canvas.drawRoundRect(w.x - 12f, w.y - TEXT - 6f, w.x + text.measureText(words.shown) + 12f, w.y + 18f, 12f, 12f, fill)
        }
        text.color = ink
        if (frame.beforeAlpha > 0f) { text.alpha = (frame.beforeAlpha * 255).toInt(); canvas.drawText(before, w.x, w.y, text) }
        if (frame.wordsAlpha > 0f) { text.alpha = (frame.wordsAlpha * 255).toInt(); canvas.drawText(words.shown, w.x, w.y, text) }
        canvas.scale(PT, PT)
        line.color = accent
        for (stroke in frame.strokes) {
            line.strokeWidth = stroke.width
            line.alpha = (stroke.alpha * 255).toInt()
            path.rewind()
            for (run in stroke.runs) {
                if (run.size < 4) continue
                path.moveTo(run[0], run[1])
                for (i in 2 until run.size - 1 step 2) path.lineTo(run[i], run[i + 1])
            }
            canvas.drawPath(path, line)
        }
        frame.pencil?.let { pencil ->
            canvas.translate(pencil.x, pencil.y)
            canvas.rotate(pencil.lean)
            line.strokeWidth = 1.3f
            line.alpha = (pencil.alpha * 255).toInt()
            path.rewind()
            // The pencil, 32 pt long, its tip at the origin: two sides, the cap, and the sharpened end.
            path.moveTo(0f, 0f); path.lineTo(-3.5f, -8f); path.lineTo(-3.5f, -32f); path.lineTo(3.5f, -32f); path.lineTo(3.5f, -8f)
            path.close()
            path.moveTo(-3.5f, -8f); path.lineTo(3.5f, -8f)
            canvas.drawPath(path, line)
        }
        canvas.restore()
        if (!still && !held) postInvalidateOnAnimation() else if (held) postInvalidateDelayed(HELD_MS)
    }

    companion object {
        /** A point at 100 % zoom in page units. */
        const val PT = 3f
        /** The room the waiting line takes: the pencil's height. */
        const val ROOM = 96f
        const val TEXT = 44f
        private const val MAX_FRAME_MS = 100L
        private const val HELD_MS = 200L
    }
}
