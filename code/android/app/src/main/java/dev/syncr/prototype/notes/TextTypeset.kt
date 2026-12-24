package dev.syncr.prototype.notes

import kotlin.math.roundToInt

/**
 * Typesetting that reproduces the Mac's note text (`DocumentLayout.swift`, `NoteDetailView.positionText`) in canvas
 * units. Pure: line breaking and glyph widths come from a [Shaper] (the phone's StaticLayout in [TextLayer]; a fixed-width
 * fake in tests), so the vertical geometry, the part that decides whether text lines up with ink, is unit tested.
 *
 * Mac metrics (measured with NSLayoutManager on the system font, see [MacMetrics]): a line is round(ascent) + round(descent)
 * tall, the paragraph's line spacing (a third of the body size) is added under every visual line, and 10 units follow a
 * paragraph. Hidden syntax is a 0.01 unit font; list markers and quote marks keep their width but are drawn clear.
 */
internal object MacMetrics {
    const val BODY = 48f
    const val LINE_SPACING = BODY / 3f
    const val PARAGRAPH_SPACING = 10f
    const val ASCENT = 0.9668f
    const val DESCENT = 0.2109f
    const val HIDDEN = 0.01f
    fun ascent(size: Float) = (size * ASCENT).roundToInt()
    fun lineHeight(size: Float) = ascent(size) + (size * DESCENT).roundToInt()
    fun headingSize(level: Int): Float = (BODY * (listOf(1.5f, 1.3f, 1.15f).getOrNull(level - 1) ?: 1.05f)).roundToInt().toFloat()
    /** The title band is the phone's own; everything below it keeps the geometry shared with the Mac. */
    const val PHONE_TITLE_SIZE = 76f
    const val PHONE_META_SIZE = 30f
    const val TEXT_X = 100f
    const val TEXT_Y = 260f
    const val TITLE_Y = 70f
    const val DEFAULT_PAGE_WIDTH = 1600f
    /** Between the text column's edge and a margin lane (the Mac's `CompanionMarginLayout.gap`). */
    const val MARGIN_GAP = 140f
    const val MARGIN_LANE_TOP = 240f
    const val MARGIN_SPACING = 24f
}

internal enum class Family { SANS, SERIF, MONO }

/** Colour roles; the painter maps them to ARGB for light and dark paper. */
internal enum class Tok { INK, SOFT, MUTED, HAIRLINE, SEPARATOR, CODE_FILL, CLEAR, GREEN, ORANGE, HIGHLIGHT, INLINE_CODE, PAGE, RED, BLUE, ACCENT,
    CODE_KEYWORD, CODE_STRING, CODE_COMMENT, CODE_NUMBER, CODE_FUNCTION, CODE_TYPE, CODE_ATTRIBUTE }

internal data class Attr(
    val size: Float = MacMetrics.BODY,
    val family: Family = Family.SANS,
    val weight: Int = 400,
    val italic: Boolean = false,
    val tok: Tok = Tok.INK,
    val strike: Boolean = false,
    val underline: Boolean = false,
    val background: Tok? = null,
    val kern: Float = 0f,
) {
    /** Takes no room and draws nothing: the Mac's 0.01 unit clear font. */
    val hidden get() = size <= MacMetrics.HIDDEN * 2
}

internal data class Run(val start: Int, val end: Int, val attr: Attr)
internal data class Seg(val start: Int, val end: Int, val x: Float)
internal data class ShapedLine(val start: Int, val end: Int, val segments: List<Seg>)

internal interface Shaper {
    /** Wraps [text] (no newline) styled by [runs] to [width]; always returns at least one line. */
    fun shape(text: String, runs: List<Run>, width: Float): List<ShapedLine>
}

internal sealed interface Prim {
    val top: Float
    val bottom: Float

    /** The left edge, to file the primitive under a horizontal tile on the unbounded canvas. */
    val left: Float get() = when (this) {
        is Text -> x
        is Fill -> x
        is Outline -> x
        is Line -> minOf(x1, x2)
        is Glyph -> x - size / 2
        is Button -> x
    }

    data class Text(val text: String, val x: Float, val baseline: Float, val attr: Attr) : Prim {
        override val top get() = baseline - attr.size
        override val bottom get() = baseline + attr.size * 0.3f
    }

    data class Fill(val x: Float, val y: Float, val w: Float, val h: Float, val radius: Float, val tok: Tok, val alpha: Float = 1f) : Prim {
        override val top get() = y
        override val bottom get() = y + h
    }

    data class Outline(val x: Float, val y: Float, val w: Float, val h: Float, val radius: Float, val tok: Tok, val width: Float = 2f) : Prim {
        override val top get() = y
        override val bottom get() = y + h
    }

    /** A feathered glyph [size] square, centred at ([x], [y]). */
    data class Glyph(val art: dev.syncr.prototype.ui.PenArt, val x: Float, val y: Float, val size: Float, val tok: Tok) : Prim {
        override val top get() = y - size / 2
        override val bottom get() = y + size / 2
    }

    /** A worded button: [label] in the middle of a dotted, rounded pen edge. */
    data class Button(val label: String, val x: Float, val y: Float, val w: Float, val h: Float, val attr: Attr) : Prim {
        override val top get() = y
        override val bottom get() = y + h
    }

    data class Line(val x1: Float, val y1: Float, val x2: Float, val y2: Float, val width: Float, val tok: Tok, val dash: List<Float> = emptyList()) : Prim {
        override val top get() = minOf(y1, y2) - width
        override val bottom get() = maxOf(y1, y2) + width
    }
}

/** One wrapped line of the document, in canvas units. [top] and [used] bound the fragment without paragraph spacing. */
internal data class VLine(val start: Int, val end: Int, val top: Float, val used: Float, val logical: Int)

/** A rendered task box: the logical line it belongs to and where it is drawn, in canvas units. */
internal data class TaskSpot(val logical: Int, val x: Float, val y: Float, val w: Float, val h: Float)

internal class DocLayout(val prims: List<Prim>, val vlines: List<VLine>, val logicalBottoms: List<Float>, val bottom: Float,
    val tasks: List<TaskSpot> = emptyList())

/**
 * Where the Mac put a text block's visual lines (native pad v1 N.3): each line's UTF-16 start in the block's text and its fragment top in
 * canvas units, both rising, and the Mac's text size as a multiple of the default. [Typeset.document] breaks its lines where these start and
 * sets each at its top, so text the pad draws lands where the Mac has it whatever the phone's own fonts and line pitch are.
 */
internal class LinePlacement(val scale: Float, private val starts: IntArray, private val tops: FloatArray) {
    val size get() = starts.size

    fun start(i: Int) = starts[i]
    fun top(i: Int) = tops[i]

    /**
     * The Mac lines that cover the logical line [start, end) (one line for an empty one), by index, or null when the Mac has no line that starts
     * exactly at [start]: the phone then lays that line out itself.
     */
    fun of(start: Int, end: Int): IntRange? {
        var lo = 0; var hi = starts.size
        while (lo < hi) { val mid = (lo + hi) ushr 1; if (starts[mid] < start) lo = mid + 1 else hi = mid }
        if (lo >= starts.size || starts[lo] != start) return null
        var last = lo
        while (last + 1 < starts.size && starts[last + 1] < maxOf(end, start + 1)) last++
        return lo..last
    }
}

internal class Typeset(private val shaper: Shaper) {
    /**
     * [gaps] adds space after the
     * paragraph at a logical line index (answers placed under their passage). With [placed] every logical line the Mac has lines for is broken
     * where the Mac broke it and set at the Mac's tops (the pad), the text size following the Mac's; the others are laid out as without it.
     */
    fun document(text: String, x: Float, y: Float, width: Float, gaps: Map<Int, Float> = emptyMap(),
        shown: Set<Int> = emptySet(), placed: LinePlacement? = null): DocLayout {
        val prims = ArrayList<Prim>()
        val vlines = ArrayList<VLine>()
        val bottoms = ArrayList<Float>()
        val tasks = ArrayList<TaskSpot>()
        val lines = TextMarkdown.lines(text)
        // Already off the main thread (the scene renderer), so large blocks are highlighted in place too.
        val code = CodeHighlight.perLine(text, lines)
        var cursor = y
        var codeBlock: FloatArray? = null // top, bottom of the current code background
        fun flushCode() {
            val b = codeBlock ?: return
            prims += Prim.Fill(x - 24, b[0], width + 48, b[1] - b[0], 14f, Tok.CODE_FILL, 0.12f)
            codeBlock = null
        }
        for ((index, line) in lines.withIndex()) {
            val macLines = placed?.of(line.start, line.end)
            val scale = if (macLines != null) placed!!.scale else 1f
            val attrs = attributesFitting(line, index in shown, code[index].orEmpty(), width).let { a -> if (scale == 1f) a else Array(a.size) { if (a[it].hidden) a[it] else a[it].copy(size = a[it].size * scale) } }
            val runs = compress(attrs)
            val shaped = when {
                macLines != null -> macLines.map { k -> macFragment(line, runs, placed!!.start(k) - line.start, if (k + 1 < placed.size) placed.start(k + 1) - line.start else line.text.length) }
                else -> shaper.shape(line.text, runs, width)
            }
            var firstFragment: FloatArray? = null
            var lastFragment: FloatArray? = null
            for ((k, sl) in shaped.withIndex()) {
                val lastOfLine = k == shaped.lastIndex
                // The tallest font among the line's glyphs; the line break counts only when nothing else is on the line.
                var size = 0f
                for (r in runs) if (r.end > sl.start && r.start < maxOf(sl.end, sl.start + 1)) size = maxOf(size, r.attr.size)
                if (runs.isEmpty()) size = MacMetrics.BODY
                val height = MacMetrics.lineHeight(size).toFloat()
                val spacing = MacMetrics.LINE_SPACING
                val paragraph = if (lastOfLine) MacMetrics.PARAGRAPH_SPACING + (gaps[index] ?: 0f) else 0f
                // The Mac's own top, and its room down to the next line (the phone's line pitch, fences and answer room are not used).
                val macIndex = macLines?.let { it.first + k }
                if (macIndex != null) cursor = placed!!.top(macIndex)
                val top = cursor
                val baseline = top + MacMetrics.ascent(size)
                for (seg in sl.segments) {
                    val attr = runs.firstOrNull { it.start <= seg.start && seg.start < it.end }?.attr ?: continue
                    if (attr.hidden || attr.tok == Tok.CLEAR || seg.end <= seg.start) continue
                    prims += Prim.Text(line.text.substring(seg.start, seg.end), x + seg.x, baseline, attr)
                }
                val macRoom = if (macIndex != null && macIndex + 1 < placed!!.size) placed.top(macIndex + 1) - top else -1f
                val fragmentHeight = if (macRoom >= 0f) macRoom else height + spacing + paragraph
                val fragment = floatArrayOf(top, top + fragmentHeight)
                if (k == 0) firstFragment = fragment
                lastFragment = fragment
                vlines += VLine(line.start + sl.start, line.start + sl.end, top, top + height + spacing, index)
                cursor += fragmentHeight
            }
            val first = firstFragment!!
            if (index !in shown) decorate(line, prims, x, width, first[0], first[1] - first[0], scale)
            if (index !in shown && line.kind is MdKind.Task) tasks += TaskSpot(index, x + line.text.takeWhile { it == ' ' || it == '\t' }.length * 12f, first[0] + 10, 34f, 34f)
            when (line.kind) {
                is MdKind.Code, is MdKind.Fence -> {
                    val b = codeBlock
                    val union = floatArrayOf(minOf(first[0], lastFragment!![0]), maxOf(first[1], lastFragment[1]))
                    val merged = if (b == null) union else floatArrayOf(minOf(b[0], union[0]), maxOf(b[1], union[1]))
                    codeBlock = merged
                    if (line.kind is MdKind.Fence && !(merged[0] == union[0] && merged[1] == union[1])) flushCode()
                }
                else -> flushCode()
            }
            bottoms += (vlines.last().used)
        }
        flushCode()
        return DocLayout(prims, vlines, bottoms, cursor, tasks)
    }

    /**
     * Each word of the visual line [v] of [line] that shows, in [text]'s offsets, from the column's left edge. With [also]
     * on the line, a word there begins at it: the place of one character.
     */
    fun words(text: String, line: MdLine, v: VLine, width: Float, also: Int? = null): List<WordSpot> {
        val shown = text.substring(v.start, v.end)
        val cut = also?.minus(v.start)?.takeIf { it > 0 && it < shown.length }
        val words = WORD.findAll(shown).flatMap {
            val (a, b) = it.range.first to it.range.last + 1
            if (cut != null && cut > a && cut < b) listOf(a to cut, cut to b) else listOf(a to b)
        }.toList()
        if (words.isEmpty()) return emptyList()
        val attrs = attributesFitting(line, false, emptyList(), width).copyOfRange(v.start - line.start, v.end - line.start)
        // One run per stretch between word edges, so the shaper says where each edge falls; a last "x" ends the line.
        val edges = (words.flatMap { listOf(it.first, it.second) } + 0 + shown.length).toSortedSet()
        val runs = compress(attrs).flatMap { run ->
            (listOf(run.start) + edges.filter { it > run.start && it < run.end } + run.end).zipWithNext { a, b -> Run(a, b, run.attr) }
        } + Run(shown.length, shown.length + 1, Attr())
        val at = shaper.shape(shown + "x", runs, NO_WRAP).flatMap { it.segments }.associate { it.start to it.x }
        return words.filterNot { (a, b) -> attrs.copyOfRange(a, b).all { it.hidden } }
            .map { (a, b) -> WordSpot(v.start + a, v.start + b, at.getValue(a), at.getValue(b)) }
    }

    /**
     * The Mac's line over [from, to) of [line], shaped on its own at no width limit so it breaks nowhere: the phone's fonts measure where each
     * run of the line starts, from the line's first glyph. Offsets stay relative to the whole logical line.
     */
    private fun macFragment(line: MdLine, runs: List<Run>, from: Int, to: Int): ShapedLine {
        val end = to.coerceIn(from, line.text.length)
        if (end <= from) return ShapedLine(from, from, emptyList())
        val clipped = runs.filter { it.end > from && it.start < end }.map { Run(maxOf(it.start, from) - from, minOf(it.end, end) - from, it.attr) }
        val shaped = shaper.shape(line.text.substring(from, end), clipped, NO_WRAP)
        val segments = shaped.flatMap { it.segments }.map { Seg(it.start + from, it.end + from, it.x) }
        return ShapedLine(from, end, segments)
    }

    private fun decorate(line: MdLine, prims: MutableList<Prim>, x: Float, width: Float, top: Float, fragment: Float, scale: Float = 1f) {
        val indent = line.text.takeWhile { it == ' ' || it == '\t' }.length * 12f
        fun label(text: String, size: Float, dx: Float) {
            val s = size * scale
            prims += Prim.Text(text, x + dx, top + MacMetrics.ascent(s), Attr(size = s, tok = Tok.MUTED))
        }
        when (val k = line.kind) {
            is MdKind.Fence -> if (k.language.isNotEmpty()) {
                // Right-aligned by the painter's measure: x is the right edge, marked by [RIGHT_ALIGNED] in place of the kern.
                prims += Prim.Text(k.language, x + width, top + MacMetrics.ascent(30f), Attr(size = 30f, tok = Tok.MUTED, kern = RIGHT_ALIGNED))
            }
            MdKind.Bullet -> label("•", MacMetrics.BODY, indent)
            is MdKind.Numbered -> label("${k.n}.", MacMetrics.BODY, indent)
            MdKind.Quote -> prims += Prim.Fill(x, top + 4, 5f, fragment - 8, 0f, Tok.SEPARATOR)
            is MdKind.Task -> {
                prims += Prim.Outline(x + indent, top + 10, 34f, 34f, 6f, Tok.MUTED, 1.5f)
                if (k.checked) prims += Prim.Text("✓", x + indent + 5, top + 10 - 2 + MacMetrics.ascent(30f), Attr(size = 30f, weight = 500, tok = Tok.INK))
            }
            is MdKind.Rule -> prims += Prim.Line(x, top + fragment / 2, x + width, top + fragment / 2, 3f, Tok.SEPARATOR,
                when (k.marker) { "---" -> emptyList(); "..." -> listOf(3f, 10f); else -> listOf(24f, 15f) })
            else -> Unit
        }
    }

    /**
     * The Mac's `attributed(...)` for one line: syntax hidden, prefixes kept or hidden as it does. With [shown] (the line
     * holds the caret or is selected) the syntax keeps its size and takes the faint colour instead, so the line's own
     * glyph sizes, and with them its height, do not change.
     */
    fun attributes(line: MdLine, shown: Boolean = false, code: List<LineSpan> = emptyList(), hideTargets: Boolean = false): Array<Attr> {
        val n = line.text.length
        val a = Array(n) { Attr() }
        fun set(range: IntRange, f: (Attr) -> Attr) {
            for (i in range.first.coerceAtLeast(0)..range.last.coerceAtMost(n - 1)) a[i] = f(a[i])
        }
        fun rel(range: IntRange) = (range.first - line.start)..(range.last - line.start)
        val hide = { r: IntRange -> if (shown) set(r) { it.copy(tok = Tok.MUTED) } else set(r) { it.copy(size = MacMetrics.HIDDEN, tok = Tok.CLEAR) } }
        val whole = 0 until n
        val prefix = 0 until line.prefixLength
        // The line of a drawing made before the companion wrote ink: it stays in the note and reads as nothing.
        val raw = line.text.trim()
        if (line.kind !is MdKind.Code && line.kind !is MdKind.Fence && raw.startsWith("![[syncr-drawing:") && raw.endsWith("]]")) {
            set(whole) { it.copy(tok = if (shown) Tok.MUTED else Tok.CLEAR) }
            return a
        }
        when (val k = line.kind) {
            is MdKind.Heading -> {
                val size = MacMetrics.headingSize(k.level)
                set(whole) { it.copy(size = size, weight = 500, kern = -0.02f) }
                hide(prefix)
            }
            MdKind.Quote -> { set(whole) { it.copy(tok = Tok.SOFT) }; set(prefix) { it.copy(tok = if (shown) Tok.MUTED else Tok.CLEAR) } }
            is MdKind.Task -> set(prefix) { it.copy(size = if (shown) MacMetrics.BODY else 16f, family = Family.MONO, tok = if (shown) Tok.MUTED else Tok.CLEAR) }
            MdKind.Bullet, is MdKind.Numbered -> set(prefix) { it.copy(tok = if (shown) Tok.MUTED else Tok.CLEAR) }
            is MdKind.Fence -> { set(whole) { it.copy(size = 34f, family = Family.MONO, tok = Tok.MUTED) }; hide(whole) }
            is MdKind.Code -> {
                set(whole) { it.copy(size = 42f, family = Family.MONO) }
                CodeHighlight.apply(a, code)
            }
            is MdKind.Rule -> set(whole) { it.copy(tok = if (shown) Tok.MUTED else Tok.CLEAR) }
            else -> Unit
        }
        for (span in line.spans) {
            val r = (span.start - line.start) until (span.end - line.start)
            when (span.kind) {
                SpanKind.BOLD -> set(r) { it.copy(weight = 700) }
                SpanKind.ITALIC -> set(r) { it.copy(italic = true) }
                SpanKind.STRIKE -> set(r) { it.copy(strike = true) }
                SpanKind.HIGHLIGHT -> set(r) { it.copy(background = Tok.HIGHLIGHT) }
                SpanKind.CODE -> set(r) { it.copy(size = 44f, family = Family.MONO, background = Tok.INLINE_CODE) }
                SpanKind.LINK, SpanKind.WIKI, SpanKind.TAG -> set(r) { it.copy(tok = Tok.INK, underline = true) }
            }
            // A link's own syntax (its target) can be long: [hideTargets] keeps it hidden even on a line that shows the rest.
            val quiet = hideTargets && (span.kind == SpanKind.LINK || span.kind == SpanKind.WIKI)
            span.syntax.forEach { if (quiet) set(rel(it)) { a -> a.copy(size = MacMetrics.HIDDEN, tok = Tok.CLEAR) } else hide(rel(it)) }
        }
        return a
    }

    /**
     * [attributes] for a line that may show its syntax, held to the rule that showing it never breaks the line anywhere
     * else than the rendered note does (§5.1). When the shown syntax of a link or note link (a long target) would add a
     * visual line at [width], that syntax stays hidden; if even then the line would grow, the line stays as it reads.
     */
    fun attributesFitting(line: MdLine, shown: Boolean, code: List<LineSpan>, width: Float): Array<Attr> {
        val full = attributes(line, shown, code)
        if (!shown || line.spans.none { (it.kind == SpanKind.LINK || it.kind == SpanKind.WIKI) && it.syntax.isNotEmpty() }) return full
        fun count(a: Array<Attr>) = shaper.shape(line.text, compress(a), width).size
        val reading = count(attributes(line, false, code))
        if (count(full) <= reading) return full
        val short = attributes(line, true, code, hideTargets = true)
        return if (count(short) <= reading) short else attributes(line, false, code)
    }

    fun compress(attrs: Array<Attr>): List<Run> {
        val runs = ArrayList<Run>()
        var start = 0
        for (i in 1..attrs.size) {
            if (i == attrs.size || attrs[i] != attrs[start]) {
                if (i > start) runs += Run(start, i, attrs[start])
                start = i
            }
        }
        return runs
    }

}

/** A width no line reaches: a line shaped at it is never wrapped. */
internal const val NO_WRAP = 1_000_000f
private val WORD = Regex("\\S+")
internal class WordSpot(val start: Int, val end: Int, val left: Float, val right: Float)

/** Marks a label (in [Attr.kern]) whose x is its right edge. */
internal const val RIGHT_ALIGNED = 9999f
