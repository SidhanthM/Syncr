package dev.syncr.prototype.notes

import kotlin.math.hypot
import kotlin.math.abs
import dev.syncr.core.handleShape
import dev.syncr.core.answerHandle
import dev.syncr.core.HandleView
import dev.syncr.core.HandlePlace
import dev.syncr.core.HandleInput
import android.view.ViewConfiguration
import android.view.View
import android.os.Build
import android.graphics.Rect
import android.graphics.Path
import android.graphics.Paint
import android.graphics.Canvas
import android.content.Context
import dev.syncr.core.AsideDropInput
import dev.syncr.core.InkParagraph
import dev.syncr.core.MarginPolicy
import dev.syncr.core.SketchRect
import dev.syncr.core.StandTo
import dev.syncr.core.StandWords
import dev.syncr.core.asideDrop

/**
 * An answer that can be dragged: [id] one of its items, standing at ([x], [y]) in canvas units. [width] by [height] and
 * [words] (from its top left) are how it looks in the hand and aside; its drawing [sketch] stands [drawingTop] down, its
 * ink [inkLeft] right of its column. [aside]: it was dragged before. [taken]: the room it takes in the text now.
 */
internal data class AnswerBox(val id: String, val anchorId: String, val x: Float, val y: Float, val width: Float, val height: Float,
    val aside: Boolean, val taken: Float, val words: List<Prim>, val sketch: String?, val inkLeft: Float, val drawingTop: Float) {
}

/** What a drop needs to know of the page: the document block, its column and its lines with words. */
internal data class DropPage(val blockId: String, val blockHead: String, val textX: Float, val columnWidth: Float,
    val lines: List<InkParagraph>,
    /** A box for each visual line's words, which the handle keeps clear of. */
    val writing: List<SketchRect>) {
    val columnRight get() = textX + columnWidth

    /** [box] let go at ([x], [y]): the core says which side, how far, and which words it now hangs from. */
    fun drop(box: AnswerBox, x: Float, y: Float, obstacles: List<SketchRect>): StandTo.Aside {
        // The lines as they lie once it has left the text.
        val left = if (box.taken == 0f) 0f else box.taken + 40f
        val closed = lines.map { line ->
            if (line.top <= box.y) line else line.copy(top = line.top - left, bottom = line.bottom - left,
                words = line.words.map { it.copy(rect = it.rect.copy(y = it.rect.y - left)) })
        }
        val dropped = asideDrop(AsideDropInput(MarginPolicy.PHONE, textX, columnRight, closed, SketchRect(x, y, box.width, box.height), obstacles))
        val start = dropped.start; val end = dropped.end
        return StandTo.Aside(if (start == null || end == null) null else StandWords(blockId, blockHead, start, end),
            dropped.side, dropped.x, dropped.y)
    }

    /** [box] put beside the column at its own height. */
    fun beside(box: AnswerBox, left: Boolean, obstacles: List<SketchRect>) =
        drop(box, if (left) textX - box.width - GAP else columnRight + GAP, box.y, obstacles)
}

/** From the column to an answer moved beside it by name; a drop nearer than [NEAR] to where it was taken puts it back. */
private const val GAP = 36f
private const val NEAR = 90f
/** The loop's middle keeps this much room on the screen, and the page slides this near the edge, in dp. */
private const val HOLD = 24f
/** The room made beside the page while something is dragged. */
internal const val DRAG_ROOM = 1600f

/** The handles of dragged answers, and the one now in the hand. Lies under the wet ink, so the pen writes over it. */
internal class DragView(context: Context, private val scene: CanvasScene, private val dry: DryInkLayer,
    private val viewport: CanvasViewport) : View(context) {
    private class Lift(val box: AnswerBox, val handle: HandlePlace, val downX: Float, val downY: Float, val grabX: Float, val grabY: Float) {
        var x = box.x
        var y = box.y
        var sx = downX
        var sy = downY
        var moved = false
    }

    var answers: List<AnswerBox> = emptyList()
        private set
    private var page: DropPage? = null
    private var lift: Lift? = null
    private var handles = emptyMap<AnswerBox, HandlePlace>()
    private var placedFor: Any? = null
    private var excludedFor: SheetMapping? = null
    var painter = TextPainter(false)
    var paper = 0
    private val dp = resources.displayMetrics.density
    private val slop = ViewConfiguration.get(context).scaledTouchSlop.toFloat()
    private val pen = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; strokeWidth = 6f; strokeCap = Paint.Cap.ROUND; strokeJoin = Paint.Join.ROUND }
    private val fill = Paint()
    private val path = Path()
    var accent: Int
        get() = pen.color
        set(value) { pen.color = value }
    /** The page slid to an edge under the answer. */
    var slid: () -> Unit = {}

    val dragging get() = lift != null

    fun show(answers: List<AnswerBox>, page: DropPage?) {
        this.answers = answers
        this.page = page
        placedFor = null
        excludedFor = null
        invalidate()
    }

    private fun obstacles(but: AnswerBox): List<SketchRect> {
        val ink = scene.inkRects(DoubleArray(0))
        val boxes = ArrayList<SketchRect>()
        for (i in 0 until ink.size / 4) if (!ink[4 * i].isNaN()) boxes += SketchRect(ink[4 * i].toFloat(), ink[4 * i + 1].toFloat(),
            (ink[4 * i + 2] - ink[4 * i]).toFloat(), (ink[4 * i + 3] - ink[4 * i + 1]).toFloat())
        answers.filter { it.aside && it.id != but.id }.forEach { boxes += SketchRect(it.x, it.y, it.width, it.height) }
        return boxes
    }

    private fun handle(box: AnswerBox): HandlePlace? {
        val m = viewport.mapping ?: return null
        val page = page ?: return null
        return answerHandle(HandleInput(SketchRect(box.x, box.y, box.width, box.height), page.textX, page.columnRight,
            page.writing + obstacles(box), HandleView(-m.tx / m.scale, (width - m.tx) / m.scale)))
    }

    /** Where the loops stand, worked out again when the page or the view across it changes. */
    private fun places(): Map<AnswerBox, HandlePlace> {
        val m = viewport.mapping ?: return emptyMap()
        val key = m.tx to m.scale
        if (key != placedFor) {
            placedFor = key
            handles = answers.filter { it.aside }.mapNotNull { box -> handle(box)?.let { box to it } }.toMap()
        }
        // Android's Back swipe leaves the loops alone, wherever they have scrolled to.
        if (Build.VERSION.SDK_INT >= 29 && m != excludedFor) {
            excludedFor = m
            systemGestureExclusionRects = handles.values.map {
                val x = (it.x * m.scale + m.tx).toInt(); val y = (it.y * m.scale + m.ty).toInt(); val r = (HOLD * dp).toInt()
                Rect(x - r, y - r, x + r, y + r)
            }
        }
        return handles
    }

    /** Where each loop is, in canvas units, for TalkBack. */
    fun loops(): List<Pair<AnswerBox, Pt>> = places().map { (box, at) -> box to (at.x to at.y) }

    /** The dragged answer whose loop is under a finger. */
    fun loopAt(sx: Float, sy: Float): AnswerBox? {
        val m = viewport.mapping ?: return null
        return places().entries.firstOrNull { (_, at) ->
            abs(at.x * m.scale + m.tx - sx) <= HOLD * dp && abs(at.y * m.scale + m.ty - sy) <= HOLD * dp
        }?.key
    }

    fun lift(box: AnswerBox, sx: Float, sy: Float): Boolean {
        val (x, y) = viewport.mapping?.toSheet(sx, sy) ?: return false
        val handle = places()[box] ?: handle(box) ?: return false
        lift = Lift(box, handle, sx, sy, x - box.x, y - box.y)
        return true
    }

    fun move(sx: Float, sy: Float) {
        val l = lift ?: return
        l.sx = sx; l.sy = sy
        if (!l.moved && hypot(sx - l.downX, sy - l.downY) <= slop) return
        if (!l.moved) { l.moved = true; removeCallbacks(edge); postOnAnimation(edge) }
        follow(l)
    }

    private fun follow(l: Lift) {
        val (x, y) = viewport.mapping?.toSheet(l.sx, l.sy) ?: return
        l.x = x - l.grabX; l.y = y - l.grabY
        invalidate()
    }

    /** While held near an edge, the page slides along. */
    private val edge: Runnable = object : Runnable {
        override fun run() {
            val l = lift ?: return
            val m = viewport.mapping ?: return
            fun push(at: Float, size: Int) = when { at < HOLD * 2 * dp -> 1f; at > size - HOLD * 2 * dp -> -1f; else -> 0f }
            val dx = push(l.sx, width); val dy = push(l.sy, height)
            if (dx != 0f || dy != 0f) {
                viewport.scrollTo(m.tx + dx * 6 * dp, m.ty + dy * 6 * dp)
                if (viewport.mapping != m) { follow(l); slid() }
            }
            postOnAnimation(this)
        }
    }

    /** Lets go. [held] is told when it never moved; [drop] where it now stands, when that is not where it was. */
    fun release(held: (AnswerBox) -> Unit, drop: (AnswerBox, StandTo) -> Unit) {
        val l = lift ?: return
        cancel()
        if (!l.moved) held(l.box)
        else if (hypot(l.x - l.box.x, l.y - l.box.y) >= NEAR) page?.let { drop(l.box, it.drop(l.box, l.x, l.y, obstacles(l.box))) }
    }

    fun cancel() {
        lift = null
        removeCallbacks(edge)
        invalidate()
    }

    fun beside(box: AnswerBox, left: Boolean): StandTo? = page?.beside(box, left, obstacles(box))

    override fun onDraw(canvas: Canvas) {
        val m = viewport.mapping ?: return
        val l = lift?.takeIf { it.moved }
        if (l == null && answers.none { it.aside }) return
        canvas.save()
        canvas.translate(m.tx, m.ty)
        canvas.scale(m.scale, m.scale)
        for ((box, at) in places()) if (box.id != l?.box?.id) drawHandle(canvas, box, at, box.x, box.y)
        if (l != null) {
            val box = l.box
            // shortcut: a page-coloured patch covers where it was, ink across it too, until it is let go.
            fill.color = paper
            val right = if (box.aside) box.x + box.width else page?.columnRight ?: (box.x + box.width)
            canvas.drawRect(box.x, box.y, right, box.y + maxOf(box.height, box.taken), fill)
            canvas.save()
            canvas.translate(l.x, l.y)
            box.words.forEach { painter.draw(canvas, it) }
            canvas.restore()
            val to = translation((l.x - box.inkLeft).toDouble(), (l.y + box.drawingTop).toDouble())
            scene.sketches.firstOrNull { it.id == box.sketch }?.strokes?.forEach { dry.draw(canvas, it, to, m.scale) }
            drawHandle(canvas, box, l.handle, l.x, l.y)
        }
        canvas.restore()
    }

    /** The handle of [box] drawn with the answer at ([x], [y]), its loop where [at] has it for where the box was. */
    private fun drawHandle(canvas: Canvas, box: AnswerBox, at: HandlePlace, x: Float, y: Float) {
        val dx = x - box.x; val dy = y - box.y
        val shape = handleShape(SketchRect(x, y, box.width, box.height), at.right, at.x + dx, at.y + dy, at.level?.plus(dx))
        path.rewind()
        for (line in listOf(shape.ring, shape.line)) line.forEachIndexed { i, p -> if (i == 0) path.moveTo(p.x, p.y) else path.lineTo(p.x, p.y) }
        canvas.drawPath(path, pen)
    }
}
