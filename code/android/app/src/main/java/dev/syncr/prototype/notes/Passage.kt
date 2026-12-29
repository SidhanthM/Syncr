package dev.syncr.prototype.notes

import dev.syncr.prototype.companion.PhoneCompanion


/**
 * A passage chosen on the page, however it was chosen: [text] as it stands at UTF-16 offset [start] of block [blockId]
 * (null: the document, not yet stored under an ID).
 */
data class Passage(val blockId: String?, val start: Int, val text: String)

/** What the Ask pill is for: typed words, handwriting (its crop and clusters, being made ahead of the tap), or both. */
data class PillSubject(val passage: Passage?, val ink: kotlinx.coroutines.Deferred<TaggedCrop?>? = null)

/** What a selection's Ask and Draw are about. */
internal sealed interface SelectionTarget {
    data class Words(val passage: Passage) : SelectionTarget
    /** The owner's handwriting, by stroke ID. */
    data class Writing(val strokes: Set<String>) : SelectionTarget
    /** One of the companion's drawings, asked about by a reply, which only draws. */
    data class Drawing(val id: String) : SelectionTarget
}

/**
 * Free words among [ids] first, as the AI Lasso takes them, else the owner's handwriting, else the drawing [replyTo] names
 * when [drawn] is all there is. [textOf] is null for a stroke. Null: nothing to ask about.
 */
internal fun selectionTarget(ids: Set<String>, textOf: (String) -> String?, drawn: Set<String>, replyTo: () -> String?): SelectionTarget? {
    for (id in ids) {
        val text = textOf(id)
        if (text == null || text.isBlank()) continue
        val span = PhoneCompanion.passage(text, 0, text.length)!!
        return SelectionTarget.Words(Passage(id, span.start, text.substring(span.start, span.end)))
    }
    val writing = ids.filterTo(LinkedHashSet()) { it !in drawn && textOf(it) == null }
    if (writing.isNotEmpty()) return SelectionTarget.Writing(writing)
    return if (ids.isNotEmpty() && drawn.containsAll(ids)) replyTo()?.let(SelectionTarget::Drawing) else null
}

/**
 * An ask being answered; nothing is in the note until the answer is whole. [key] becomes the thread ID unless [reply]
 * (appended there). [done]: last letter here and cursor gone.
 */
data class LiveAsk(val key: String, val noteId: String, val blockId: String, val passage: String, val start: Int,
    val question: String, val answer: String = "", val reply: String? = null, val done: Boolean = false,
    /** Stopped by the owner: what was written then ([written]); it says so until more is. */
    val stopped: Any? = null)

/** Where [passage] is in [text] now, nearest to [start]: words may have been typed round it meanwhile. Null when it is gone. */
internal fun nearest(text: String, passage: String, start: Int): Int? =
    generateSequence(text.indexOf(passage)) { text.indexOf(passage, it + 1) }.takeWhile { it >= 0 }
        .minByOrNull { kotlin.math.abs(it - start) }

/** One block's words as the page sets them: where its column starts, how wide it is and the room it leaves under paragraphs. */
internal class TextArea(val blockId: String, val text: String, val x: Float, val y: Float, val width: Float, val gaps: Map<Int, Float> = emptyMap())

/** Passage inside [polygon] (canvas units): first to last word with middle inside, in the first block with any. Null if none. */
internal fun lassoPassage(areas: List<TextArea>, polygon: List<Pt>, shaper: Shaper): Passage? {
    if (polygon.size < 3) return null
    val bounds = Bounds.of(polygon) ?: return null
    val typeset = Typeset(shaper)
    for (area in areas) {
        val lines = TextMarkdown.lines(area.text)
        var from = Int.MAX_VALUE
        var to = 0
        for (v in typeset.document(area.text, area.x, area.y, area.width, area.gaps).vlines) {
            val middle = v.top + (v.used - MacMetrics.LINE_SPACING - v.top) / 2
            if (middle < bounds.top || middle > bounds.bottom || v.end <= v.start) continue
            for (word in typeset.words(area.text, lines[v.logical], v, area.width)) {
                if (!pointInPolygon(area.x + (word.left + word.right) / 2, middle, polygon)) continue
                from = minOf(from, word.start); to = maxOf(to, word.end)
            }
        }
        if (to > from) return Passage(area.blockId, from, area.text.substring(from, to))
    }
    return null
}

/** Changes when the owner writes: typed or by hand. */
internal fun dev.syncr.core.NoteSnapshot.written(): Any = textBlocks.map { it.head.operationId } to strokes.size
