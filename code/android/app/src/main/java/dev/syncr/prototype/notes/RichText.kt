package dev.syncr.prototype.notes

import dev.syncr.core.CompanionSource
import dev.syncr.core.MessageWho

internal fun Prim.shifted(dx: Float, dy: Float): Prim = when (this) {
    is Prim.Text -> copy(x = x + dx, baseline = baseline + dy)
    is Prim.Fill -> copy(x = x + dx, y = y + dy)
    is Prim.Outline -> copy(x = x + dx, y = y + dy)
    is Prim.Line -> copy(x1 = x1 + dx, y1 = y1 + dy, x2 = x2 + dx, y2 = y2 + dy)
    is Prim.Glyph -> copy(x = x + dx, y = y + dy)
}

/** Companion text laid out at the origin; [moved] places it. */
internal class RichResult(val prims: List<Prim>, val height: Float, val controls: List<CardControl> = emptyList()) {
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
                cursor += pitch(line)
            }
            cursor += size * 0.2f
            i++
        }
        return RichResult(prims, cursor - y)
    }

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
     * [body], [width] wide, with its glyph controls: a row of them above it, or when [folded] one line holding [summary]
     * between the open and dismiss glyphs. [pinned] is null for a thread that has no state to pin or dismiss. A [writing]
     * thread has only Stop.
     */
    fun framed(id: String, body: RichResult, width: Float, summary: String, folded: Boolean, pinned: Boolean?, writing: Boolean = false): RichResult {
        val mid = CardControl.ROW / 2
        val actions = if (writing) listOf(CardAction.STOP) else if (folded) listOfNotNull(CardAction.FOLD, CardAction.DISMISS.takeIf { pinned != null })
            else listOfNotNull(CardAction.REPLY, CardAction.PIN.takeIf { pinned != null }, CardAction.FOLD, CardAction.MORE,
                CardAction.DISMISS.takeIf { pinned != null })
        val controls = actions.mapIndexed { i, action ->
            CardControl(id, action, width - CardControl.PITCH * (actions.size - i - 0.5f), mid,
                on = if (action == CardAction.PIN) pinned == true else action == CardAction.FOLD && folded)
        }
        val prims = ArrayList<Prim>()
        for (c in controls) prims += Prim.Glyph(c.art, c.x, c.y, CardControl.SIZE, if (c.action == CardAction.PIN && c.on) Tok.ACCENT else Tok.INK)
        if (!folded || writing) return RichResult(prims + body.moved(0f, CardControl.ROW), CardControl.ROW + body.height, controls)
        val attr = Attr(size = 44f, family = Family.SERIF, italic = true, tok = Tok.SOFT)
        val room = width - CardControl.PITCH * actions.size - 28f
        val line = summary.trim().substringBefore('\n')
        val fits = shaper.shape(line, listOf(Run(0, line.length, attr)), room).first().end
        val shown = if (fits < line.length || line.length < summary.trim().length) line.take(fits).trimEnd() + "…" else line
        prims += Prim.Text(shown, 28f, mid + MacMetrics.ascent(44f) / 2f, attr)
        return RichResult(prims, CardControl.ROW, controls)
    }

    /** A conversation under its passage: each message labelled by who spoke, the companion's with a rule beside it. */
    fun thread(messages: List<Pair<MessageWho, String>>, x: Float, y: Float, width: Float): RichResult {
        val prims = ArrayList<Prim>()
        var cursor = y
        for ((who, text) in messages) {
            val label = if (who == MessageWho.YOU) "You" else "Companion"
            prims += Prim.Text(label, x + 28f, cursor + MacMetrics.ascent(30f), Attr(size = 30f, tok = Tok.MUTED))
            cursor += MacMetrics.lineHeight(30f) + 8f
            val start = cursor
            val words = body(text, x + 28f, cursor, width - 28f, 44f, if (who == MessageWho.YOU) Tok.SOFT else Tok.INK)
            prims += words.prims
            if (who == MessageWho.COMPANION) prims += Prim.Fill(x, start, 4f, words.height, 0f, Tok.SEPARATOR)
            cursor += words.height + 22f
        }
        return RichResult(prims, cursor - y)
    }
}
