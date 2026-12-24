package dev.syncr.prototype.notes

import dev.syncr.prototype.companion.PhoneCompanion

/**
 * A passage chosen on the page, however it was chosen: [text] as it stands at UTF-16 offset [start] of block [blockId]
 * (null: the document, not yet stored under an ID).
 */
data class Passage(val blockId: String?, val start: Int, val text: String)

/** What the Ask pill is for: typed words, handwriting (its crop and clusters, being made ahead of the tap), or both. */
data class PillSubject(val passage: Passage?, val ink: kotlinx.coroutines.Deferred<TaggedCrop?>? = null)

/**
 * An ask being answered on the page: none of it is in the note until the answer is whole. [key] becomes the thread's ID,
 * unless it is a [reply], which goes on the end of that thread. [done]: the last letter is here and the cursor has left.
 */
data class LiveAsk(val key: String, val noteId: String, val blockId: String, val passage: String, val start: Int,
    val question: String, val answer: String = "", val reply: String? = null, val done: Boolean = false,
    /** Stopped by the owner: what was written then ([written]); it says so until more is. */
    val stopped: Any? = null)

/** Where [passage] is in [text] now, nearest to [start]: words may have been typed round it meanwhile. Null when it is gone. */
internal fun nearest(text: String, passage: String, start: Int): Int? =
    generateSequence(text.indexOf(passage)) { text.indexOf(passage, it + 1) }.takeWhile { it >= 0 }
        .minByOrNull { kotlin.math.abs(it - start) }

/** The paragraph of [text] that holds offset [at], as a passage; null for a blank one. */
internal fun paragraphAt(blockId: String?, text: String, at: Int): Passage? {
    val here = at.coerceIn(0, text.length)
    val from = text.lastIndexOf('\n', here - 1) + 1
    val to = text.indexOf('\n', here).let { if (it < 0) text.length else it }
    if (text.substring(from, to).isBlank()) return null
    val span = PhoneCompanion.passage(text, from, to)!!
    return Passage(blockId, span.start, text.substring(span.start, span.end))
}

/** One block's words as the page sets them: where its column starts, how wide it is and the room it leaves under paragraphs. */
internal class TextArea(val blockId: String, val text: String, val x: Float, val y: Float, val width: Float, val gaps: Map<Int, Float> = emptyMap())

/**
 * The passage inside a loop drawn round the page ([polygon], canvas units): from the first word whose middle is inside to
 * the last, in the first block that has any. Null when the loop holds no words.
 */
internal fun lassoPassage(areas: List<TextArea>, polygon: List<Pt>, shaper: Shaper): Passage? {
    val loop = LassoHit(polygon)
    val bounds = loop.bounds ?: return null
    val typeset = Typeset(shaper)
    val word = Regex("\\S+")
    for (area in areas) {
        val lines = TextMarkdown.lines(area.text)
        var from = Int.MAX_VALUE
        var to = 0
        for (v in typeset.document(area.text, area.x, area.y, area.width, area.gaps).vlines) {
            val middle = v.top + (v.used - MacMetrics.LINE_SPACING - v.top) / 2
            if (middle < bounds.top || middle > bounds.bottom || v.end <= v.start) continue
            val line = lines[v.logical]
            val shown = area.text.substring(v.start, v.end)
            val words = word.findAll(shown).map { it.range.first to it.range.last + 1 }.toList()
            val attrs = typeset.attributes(line).copyOfRange(v.start - line.start, v.end - line.start)
            // One run per stretch between word edges, so the shaper says where each edge falls; a last "x" ends the line.
            val edges = (words.flatMap { listOf(it.first, it.second) } + 0 + shown.length).toSortedSet()
            val runs = typeset.compress(attrs).flatMap { run ->
                (listOf(run.start) + edges.filter { it > run.start && it < run.end } + run.end).zipWithNext { a, b -> Run(a, b, run.attr) }
            } + Run(shown.length, shown.length + 1, Attr())
            val at = shaper.shape(shown + "x", runs, NO_WRAP).flatMap { it.segments }.associate { it.start to it.x }
            for ((a, b) in words) {
                if (attrs.copyOfRange(a, b).all { it.hidden }) continue
                if (!loop.contains(area.x + (at.getValue(a) + at.getValue(b)) / 2, middle)) continue
                from = minOf(from, v.start + a); to = maxOf(to, v.start + b)
            }
        }
        if (to > from) return Passage(area.blockId, from, area.text.substring(from, to))
    }
    return null
}

/** Changes when the owner writes: typed or by hand. */
internal fun dev.syncr.core.NoteSnapshot.written(): Any = textBlocks.map { it.head.operationId } to strokes.size
