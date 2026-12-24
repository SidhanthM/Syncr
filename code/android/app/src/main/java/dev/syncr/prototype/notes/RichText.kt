package dev.syncr.prototype.notes

import dev.syncr.core.CompanionSource
import dev.syncr.core.MessageWho

internal fun Prim.shifted(dx: Float, dy: Float): Prim = when (this) {
    is Prim.Text -> copy(x = x + dx, baseline = baseline + dy)
    is Prim.Fill -> copy(x = x + dx, y = y + dy)
    is Prim.Outline -> copy(x = x + dx, y = y + dy)
    is Prim.Line -> copy(x1 = x1 + dx, y1 = y1 + dy, x2 = x2 + dx, y2 = y2 + dy)
    is Prim.Glyph -> copy(x = x + dx, y = y + dy)
    is Prim.Button -> copy(x = x + dx, y = y + dy)
}

/** Companion text laid out at the origin; [moved] places it. */
internal class RichResult(val prims: List<Prim>, val height: Float, val controls: List<CardControl> = emptyList(),
    /** Where the next letter would come: the end of the last line of words, on its baseline. */
    val end: Pt? = null) {
    fun moved(dx: Float, dy: Float): List<Prim> = prims.map { it.shifted(dx, dy) }
    /** Appends the card, its words and its controls, with its top left at ([dx], [dy]). */
    fun place(dx: Float, dy: Float, prims: MutableList<Prim>, controls: MutableList<CardControl>) {
        prims += moved(dx, dy)
        controls += this.controls.map { it.moved(dx, dy) }
    }
}

/**
 * The companion's words: paragraphs, ordered and unordered lists, inline code, bold, italic and fenced code blocks
 * (contract ai-companion-v2: answers may contain lists, inline code and fenced code). Serif for prose, like the Mac's
 * margin cards (`MarginCard`, 50 units); code in a monospaced block on the code fill. Pure.
 */
internal class RichText(private val shaper: Shaper) {
    private val typeset = Typeset(shaper)
    private val bullet = Regex("^\\s*[-*] +(.*)$")
    private val numbered = Regex("^\\s*([0-9]+)\\. +(.*)$")
    private val fence = Regex("^\\s*```(.*)$")

    fun body(text: String, x: Float, y: Float, width: Float, size: Float, tok: Tok): RichResult {
        val prims = ArrayList<Prim>()
        var cursor = y
        var end: Pt? = null
        val pitch = { s: Float -> MacMetrics.lineHeight(s) + s / 4f }
        val lines = text.replace("\r", "").trimEnd('\n').split("\n")
        var i = 0
        while (i < lines.size) {
            val raw = lines[i]
            val f = fence.find(raw)
            if (f != null) {
                val language = f.groupValues[1].trim()
                val code = ArrayList<String>()
                i++
                while (i < lines.size && !fence.matches(lines[i])) { code += lines[i]; i++ }
                i++ // closing fence, or the end of an unfinished block
                val codeSize = size * 0.76f
                val inner = ArrayList<Prim>()
                var y2 = cursor + 14f
                if (language.isNotEmpty()) {
                    inner += Prim.Text(language, x + width - 16f, y2 + MacMetrics.ascent(codeSize * 0.8f), Attr(size = codeSize * 0.8f, tok = Tok.MUTED, kern = RIGHT_ALIGNED))
                }
                // A reply's block is small and this runs off the main thread, so it is highlighted in place.
                val spans = CodeHighlight.perLine(code.joinToString("\n"), codeLines(code, language))
                for ((n, c) in code.withIndex()) {
                    val attrs = Array(c.length) { Attr(size = codeSize, family = Family.MONO) }
                    CodeHighlight.apply(attrs, spans[n].orEmpty())
                    val runs = typeset.compress(attrs)
                    val shaped = shaper.shape(c, runs, width - 32f)
                    for (sl in shaped) {
                        for (seg in sl.segments) {
                            val attr = runs.firstOrNull { it.start <= seg.start && seg.start < it.end }?.attr ?: continue
                            inner += Prim.Text(c.substring(seg.start, seg.end), x + 16f + seg.x, y2 + MacMetrics.ascent(codeSize), attr)
                        }
                        y2 += pitch(codeSize)
                    }
                }
                y2 += 14f
                prims += Prim.Fill(x, cursor, width, y2 - cursor, 14f, Tok.CODE_FILL, 0.12f)
                prims += inner
                cursor = y2 + size * 0.3f
                continue
            }
            if (raw.isBlank()) { cursor += size * 0.4f; i++; continue }
            val b = bullet.find(raw)
            val n = numbered.find(raw)
            val content = b?.groupValues?.get(1) ?: n?.groupValues?.get(2) ?: raw
            val indent = if (b != null || n != null) size * 1.1f else 0f
            if (b != null) prims += Prim.Text("•", x + indent * 0.2f, cursor + MacMetrics.ascent(size), Attr(size = size, family = Family.SERIF, tok = Tok.MUTED))
            if (n != null) prims += Prim.Text("${n.groupValues[1]}.", x, cursor + MacMetrics.ascent(size), Attr(size = size, family = Family.SERIF, tok = Tok.MUTED))
            val attrs = inlineAttrs(content, size, tok)
            val runs = typeset.compress(attrs)
            for (sl in shaper.shape(content, runs, width - indent)) {
                var line = size
                for (r in runs) if (r.end > sl.start && r.start < maxOf(sl.end, sl.start + 1) && !r.attr.hidden) line = maxOf(line, r.attr.size)
                for (seg in sl.segments) {
                    val attr = runs.firstOrNull { it.start <= seg.start && seg.start < it.end }?.attr ?: continue
                    if (attr.hidden || seg.end <= seg.start) continue
                    prims += Prim.Text(content.substring(seg.start, seg.end), x + indent + seg.x, cursor + MacMetrics.ascent(line), attr)
                }
                if (sl.end > sl.start) end = x + indent + widthOf(content.substring(sl.start, sl.end),
                    runs.mapNotNull { r -> Run(maxOf(r.start, sl.start) - sl.start, minOf(r.end, sl.end) - sl.start, r.attr).takeIf { it.end > it.start } }) to
                    cursor + MacMetrics.ascent(line)
                cursor += pitch(line)
            }
            cursor += size * 0.2f
            i++
        }
        return RichResult(prims, cursor - y, end = end)
    }

    /** How wide [text] styled by [runs] is on one line: where the shaper puts a letter after it. */
    internal fun widthOf(text: String, runs: List<Run>): Float =
        shaper.shape(text + "x", runs + Run(text.length, text.length + 1, Attr()), NO_WRAP).first().segments.lastOrNull()?.x ?: 0f

    private fun inlineAttrs(text: String, size: Float, tok: Tok): Array<Attr> {
        val a = Array(text.length) { Attr(size = size, family = Family.SERIF, tok = tok) }
        for (span in TextMarkdown.inline(text)) {
            val range = span.start until span.end
            for (k in range) a[k] = when (span.kind) {
                SpanKind.CODE -> a[k].copy(size = size * 0.88f, family = Family.MONO, background = Tok.INLINE_CODE)
                SpanKind.BOLD -> a[k].copy(weight = 700)
                SpanKind.ITALIC -> a[k].copy(italic = true)
                SpanKind.STRIKE -> a[k].copy(strike = true)
                else -> a[k]
            }
            for (s in span.syntax) for (k in s) a[k] = a[k].copy(size = MacMetrics.HIDDEN, tok = Tok.CLEAR)
        }
        return a
    }

    /** The block's lines as the Markdown reader would see them, so [CodeHighlight.perLine] can map spans back onto each. */
    private fun codeLines(code: List<String>, language: String): List<MdLine> {
        var at = 0
        return code.map { c -> MdLine(MdKind.Code(language), at, at + c.length, at, c, emptyList()).also { at += c.length + 1 } }
    }

    private fun sources(sources: List<CompanionSource>, x: Float, y: Float, width: Float): RichResult {
        if (sources.isEmpty()) return RichResult(emptyList(), 0f)
        val text = sources.joinToString("\n") { "↗ ${it.title} — ${hostOf(it.url)}" }
        return body(text, x, y, width, 32f, Tok.MUTED)
    }

    private fun hostOf(url: String) = url.substringAfter("://").substringBefore('/').ifEmpty { url }

    /** A margin note: a small dot, then the words in 50 unit serif, 56 units in from the card's left edge (card width 1000). */
    fun margin(text: String, sources: List<CompanionSource>, x: Float, y: Float, dot: Tok): RichResult {
        val inner = 1000f - 56f
        val prims = ArrayList<Prim>()
        prims += Prim.Fill(x, y + 26f, 20f, 20f, 10f, dot)
        val words = body(text, x + 56f, y, inner, 50f, Tok.INK)
        prims += words.prims
        var h = words.height
        val src = sources(sources, x + 56f, y + h + 16f, inner)
        if (src.height > 0) { prims += src.prims; h += 16f + src.height }
        return RichResult(prims, h)
    }

    /**
     * A row of worded buttons for the answer [id], from [x] with its top at [y] + the gap over it: drawn only when [shown],
     * the room being the caller's either way. [said] tells TalkBack which answer they are about.
     */
    fun row(id: String, actions: List<CardAction>, x: Float, y: Float, shown: Boolean, folded: Boolean = false, said: String = "",
        why: String? = null, width: Float = Float.MAX_VALUE): RichResult {
        if (!shown) return RichResult(emptyList(), CardControl.ROW)
        val prims = ArrayList<Prim>()
        val controls = ArrayList<CardControl>()
        var left = x
        for (action in actions) {
            val label = when (action) {
                CardAction.REPLY -> "Reply"
                CardAction.FOLD -> if (folded) "Open" else "Fold"
                CardAction.DISMISS -> "×"
                CardAction.QUIET -> "Only when I ask"
                CardAction.STOP -> "Stop"
                CardAction.ASK_AGAIN -> "Ask again"
                CardAction.RENAME, CardAction.MOVE, CardAction.ASK -> continue
            }
            val attr = Attr(size = BUTTON_TEXT, tok = if (action == CardAction.DISMISS) Tok.MUTED else Tok.INK)
            val w = if (action == CardAction.DISMISS) CardControl.BUTTON
                else widthOf(label, listOf(Run(0, label.length, attr))) + 2 * BUTTON_SIDE
            val top = y + BUTTON_GAP
            prims += Prim.Button(label, left, top, w, CardControl.BUTTON, attr)
            controls += CardControl(id, action, left + w / 2, top + CardControl.BUTTON / 2, folded && action == CardAction.FOLD, w, said = said)
            left += w + BUTTON_SPACING
        }
        if (why == null) return RichResult(prims, CardControl.ROW, controls)
        // After the last button, or on a line of its own where it does not fit there.
        val attr = Attr(size = 40f, tok = Tok.MUTED)
        val below = left + widthOf(why, listOf(Run(0, why.length, attr))) > x + width
        prims += if (below) Prim.Text(why, x, y + CardControl.ROW + MacMetrics.ascent(40f), attr)
            else Prim.Text(why, left, y + BUTTON_GAP + CardControl.BUTTON / 2 + MacMetrics.ascent(40f) / 2f, attr)
        return RichResult(prims, CardControl.ROW + if (below) WHY_LINE else 0f, controls)
    }

    /** A folded answer: one line of its own first words, and Open. The whole line opens it. */
    fun foldedLine(id: String, summary: String, x: Float, y: Float, width: Float, drawing: List<InkPreview> = emptyList()): RichResult {
        val (mini, miniWidth) = mini(drawing, x, y + BUTTON_GAP + CardControl.BUTTON / 2)
        val indent = if (mini.isEmpty()) 0f else miniWidth + BUTTON_SPACING
        val attr = Attr(size = 44f, family = Family.SERIF, tok = Tok.SOFT)
        val open = widthOf("Open", listOf(Run(0, 4, Attr(size = BUTTON_TEXT)))) + 2 * BUTTON_SIDE
        val line = summary.trim().substringBefore('\n')
        val fits = shaper.shape(line, listOf(Run(0, line.length, attr)), width - indent - open - BUTTON_SPACING).first().end
        val shown = if (fits < line.length || line.length < summary.trim().length) line.take(fits).trimEnd() + "…" else line
        val top = y + BUTTON_GAP
        val prims = mini + listOf(Prim.Text(shown, x + indent, top + CardControl.BUTTON / 2 + MacMetrics.ascent(44f) / 2f, attr),
            Prim.Button("Open", x + width - open, top, open, CardControl.BUTTON, Attr(size = BUTTON_TEXT)))
        val whole = CardControl(id, CardAction.FOLD, x + width / 2, top + CardControl.BUTTON / 2, on = true, w = width, said = shown)
        return RichResult(prims, CardControl.ROW, listOf(whole))
    }

    /**
     * A folded answer's [drawing] at line height, from its own strokes, its left edge at [x] and its middle at [middle]: the
     * lines, and how wide they are.
     */
    private fun mini(drawing: List<InkPreview>, x: Float, middle: Float): Pair<List<Prim>, Float> {
        val boxes = drawing.mapNotNull { StrokeBounds.of(it.channels, 0f) }
        if (boxes.isEmpty()) return emptyList<Prim>() to 0f
        val left = boxes.minOf { it.left }; val top = boxes.minOf { it.top }
        val wide = boxes.maxOf { it.right } - left; val high = boxes.maxOf { it.bottom } - top
        val k = minOf(MINI_HEIGHT / maxOf(1f, high), MINI_WIDTH / maxOf(1f, wide))
        val lines = ArrayList<Prim>()
        for (stroke in drawing) {
            val xs = stroke.channels.x; val ys = stroke.channels.y
            var fromX = 0f; var fromY = 0f
            for (i in xs.indices) {
                val toX = x + (xs[i] - left) * k; val toY = middle + (ys[i] - top - high / 2) * k
                // Points closer than the line is wide add nothing at this size.
                if (i > 0 && i < xs.lastIndex && kotlin.math.abs(toX - fromX) + kotlin.math.abs(toY - fromY) < MINI_PEN) continue
                if (i > 0) lines += Prim.Line(fromX, fromY, toX, toY, MINI_PEN, Tok.SOFT)
                fromX = toX; fromY = toY
            }
        }
        return lines to wide * k
    }

    /**
     * The card of the answer [id], [width] wide: [body], then [under] units kept for its drawing, then its row when it has
     * one ([actions] empty: no room for any). Folded, it is one line. A [cursor] stands after the last letter still arriving.
     */
    fun framed(id: String, body: RichResult, width: Float, summary: String, actions: List<CardAction>, shown: Boolean = true,
        folded: Boolean = false, under: Float = 0f, cursor: Boolean = false, why: String? = null, drawing: List<InkPreview> = emptyList()): RichResult {
        if (folded) return foldedLine(id, summary, 0f, 0f, width, drawing)
        var words = body.prims
        var height = body.height
        if (cursor) {
            val (x, baseline) = body.end ?: (0f to MacMetrics.ascent(44f).toFloat())
            words = words + Prim.Fill(x + 4f, baseline - 42f, 6f, 54f, 0f, Tok.ACCENT)
            height = maxOf(height, baseline + 20f)
        }
        height += under
        if (actions.isEmpty()) return RichResult(words, height, end = body.end)
        val row = row(id, actions, 0f, height, shown, why = why, width = width)
        return RichResult(words + row.prims, height + row.height, row.controls, body.end)
    }

    /** A conversation under its passage: the answers in ink, and what the owner said back in a softer ink. */
    fun thread(messages: List<Pair<MessageWho, String>>, x: Float, y: Float, width: Float): RichResult {
        val prims = ArrayList<Prim>()
        var cursor = y
        var end: Pt? = null
        for ((i, message) in messages.withIndex()) {
            val (who, text) = message
            if (i > 0) cursor += 22f
            val words = body(text, x, cursor, width, 44f, if (who == MessageWho.YOU) Tok.SOFT else Tok.INK)
            prims += words.prims
            cursor += words.height
            end = words.end
        }
        return RichResult(prims, cursor - y, end = end)
    }

    private companion object {
        const val BUTTON_TEXT = 46f
        /** Beside a button's words, between buttons, and over a row. */
        const val BUTTON_SIDE = 44f
        /** The folded line's drawing: its height, its most width, and its line, as on the Mac. */
        const val MINI_HEIGHT = 48f
        const val MINI_WIDTH = 150f
        const val MINI_PEN = 2.5f
        const val WHY_LINE = 64f
        const val BUTTON_SPACING = 36f
        const val BUTTON_GAP = 16f
    }
}
