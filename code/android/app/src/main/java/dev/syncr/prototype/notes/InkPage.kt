package dev.syncr.prototype.notes

import dev.syncr.core.Command
import dev.syncr.core.CommandBody
import dev.syncr.core.CompanionBody
import dev.syncr.core.CompanionMutation
import dev.syncr.core.MarkMutation
import dev.syncr.core.InkDrawn
import dev.syncr.core.InkHeld
import dev.syncr.core.InkHomeInput
import dev.syncr.core.InkInside
import dev.syncr.core.InkLayoutInput
import dev.syncr.core.InkPlaced
import dev.syncr.core.InkTied
import dev.syncr.core.layoutInk
import dev.syncr.core.InkParagraph
import dev.syncr.core.InkTie
import dev.syncr.core.InkWord
import dev.syncr.core.NoteKind
import dev.syncr.core.NoteSnapshot
import dev.syncr.core.SampleChannels
import dev.syncr.core.SketchRect
import dev.syncr.core.TextBlockView
import dev.syncr.core.TextRole
import dev.syncr.core.inkHome
import dev.syncr.core.inkTies
import kotlin.math.hypot
import kotlin.math.max

// Ink keeps its words (answers-v1 A). The core decides what a stroke belongs to; this measures the page's text for it.
// All of it runs on the core's worker, after a stroke is saved: never between the pen and the screen.

/**
 * Gives the strokes the queue saves their homes, each by a command of its own that one Undo takes back with the stroke
 * (`NotesRepository.history`). A stroke is saved and shown as before; should this fail, it stays without a home, which is allowed,
 * and gets one before the words are next edited. Worker only.
 */
internal class InkHoming(private val session: CoreSession, private val newId: () -> String) {
    /** The page as the view last laid it out; nothing is homed until there is one of the open note. */
    @Volatile var shown: InkShown? = null
    var shaper: () -> Shaper = ::AndroidShaper
    private val page by lazy { InkPage(shaper()) }
    private val made = LinkedHashSet<String>()

    /** Ink of an old note gets its homes just before its words are first edited, by the page it was shown on. */
    fun beforeSubmit(handle: NoteAccess, command: Command) {
        quietly {
            val note = session.current.snapshot ?: return@quietly false
            val words = documentOf(note) ?: return@quietly false
            val marks = (command.body as? CommandBody.Marks)?.mutations ?: return@quietly false
            if (marks.none { it is MarkMutation.SpliceText && it.markId == words.id }) return@quietly false
            save(handle, note, session.current.samples::get, untied(note))
        }
    }

    /** The queue saved [command]; [more] of its gesture is still to come. True when something was saved, so [note] is stale. */
    fun after(handle: NoteAccess, note: NoteSnapshot, samples: (String) -> SampleChannels?, command: Command, more: Boolean): Boolean {
        (command.body as? CommandBody.Marks)?.mutations?.forEach {
            if (it is MarkMutation.AddStroke) made += it.markId else if (it is MarkMutation.TransformStroke) made += it.markId
        }
        if (more || made.isEmpty()) return false
        val strokes = made.toList()
        made.clear()
        return quietly { save(handle, note, samples, strokes) }
    }

    private fun save(handle: NoteAccess, note: NoteSnapshot, samples: (String) -> SampleChannels?, strokes: List<String>): Boolean {
        val shown = shown?.takeIf { it.noteId == note.noteId } ?: return false
        val head = documentOf(note)?.head?.operationId ?: return false
        // One command takes 1,024 changes; an anchor comes before the records that hang from it.
        val parts = page.homes(note, samples, shown, strokes).chunked(1024)
        for (part in parts) handle.submit(Command(newId(), listOf(head), CommandBody.CompanionMarks(part)))
        return parts.isNotEmpty()
    }

    /** A home is never worth a failed save: whatever goes wrong here, the queue goes on. */
    private inline fun quietly(block: () -> Boolean): Boolean = try { block() } catch (_: Exception) { false }
}

/** The page as the view last laid it out: every room under its paragraphs, and where ink with a home is shown now. */
internal class InkShown(val noteId: String, val gaps: Map<Int, Float> = emptyMap(), val shifts: Map<String, Pt> = emptyMap(),
    /** Of [gaps], the room of answers and pictures: it counts as the foot of its paragraph, so the owner's ink goes below it. */
    val feet: Map<Int, Float> = emptyMap())

internal fun documentOf(note: NoteSnapshot): TextBlockView? = if (note.kind == NoteKind.CANVAS) null
    else note.textBlocks.firstOrNull { it.role == TextRole.DOCUMENT && !it.tombstone }

internal class InkPage(private val shaper: Shaper) {
    private var laid: Pair<Triple<String, Float, Map<Int, Float>>, DocLayout>? = null
    private val typeset = Typeset(shaper)

    /** The records that give [strokes] their homes on [note]'s page as [shown]: none on a canvas or without words. */
    fun homes(note: NoteSnapshot, samples: (String) -> SampleChannels?, shown: InkShown, strokes: Collection<String>): List<CompanionMutation> {
        val document = documentOf(note) ?: return emptyList()
        val live = note.strokes.filter { !it.tombstone }.associateBy { it.id }
        fun bounds(id: String): SketchRect? {
            val stroke = live[id] ?: return null
            return inkBox(samples(id) ?: return null, brushWidth(stroke.brush), stroke.transform)
        }
        fun shift(id: String) = shown.shifts[id] ?: (0f to 0f)
        val drawn = strokes.mapNotNull { id -> bounds(id)?.let { InkDrawn(id, it, shift(id).first, shift(id).second) } }
        if (drawn.isEmpty()) return emptyList()
        // Only a drawing near enough to take a stroke in matters to it, and only its lines need a box for each word.
        val boxes = drawn.map { it.bounds.moved(it.dx, it.dy) }
        val tied = inkTies(note.companionItems).mapNotNull { tie ->
            if (tie.blockId != document.id || tie.room == null) return@mapNotNull null
            bounds(tie.stroke)?.let { InkHeld(tie, it, shift(tie.stroke).first, shift(tie.stroke).second) }
        }
        val near = tied.groupBy { it.tie.anchorId }.values.filter { drawing ->
            val box = drawing.map { it.bounds.moved(it.dx, it.dy) }.reduce(::union)
            boxes.any { it.meets(box, NEAR_DRAWING) }
        }.flatten()
        val width = max(200f, document.width - 200f)
        return inkHome(InkHomeInput(MacMetrics.TEXT_X, MacMetrics.TEXT_X + width, document.id,
            paragraphs(document.text, width, shown.gaps, boxes + near.map { it.bounds.moved(it.dx, it.dy) }, shown.feet),
            near, drawn, note.companionItems.size.toUInt()))
    }

    /** The document's paragraphs as shown: a box for each word on the lines level with [ink], one box a line elsewhere. */
    fun paragraphs(text: String, width: Float, gaps: Map<Int, Float>, ink: List<Bounds>, feet: Map<Int, Float> = emptyMap()): List<InkParagraph> {
        val key = Triple(text, width, gaps)
        val layout = laid?.takeIf { it.first == key }?.second
            ?: typeset.document(text, MacMetrics.TEXT_X, MacMetrics.TEXT_Y, width, gaps).also { laid = key to it }
        return inkParagraphs(typeset, text, MacMetrics.TEXT_X, width, layout, ink, feet)
    }

    private companion object {
        /** How near a drawing a stroke must be to be asked about with it: more than the core's own reach. */
        const val NEAR_DRAWING = 100f
    }
}

/** An underline is drawn just below its line. */
private const val UNDER_LINE = 30f

/** [layout]'s paragraphs: a box for each word on the lines level with [ink], one box a line elsewhere. Offsets are UTF-8 bytes. */
internal fun inkParagraphs(typeset: Typeset, text: String, x: Float, width: Float, layout: DocLayout, ink: List<Bounds>,
    feet: Map<Int, Float> = emptyMap()): List<InkParagraph> {
        val logical = TextMarkdown.lines(text)
        val byLine = layout.vlines.groupBy { it.logical }
        var at = 0
        var bytes = 0
        fun byteAt(index: Int): Int {
            bytes += text.substring(at, index).toByteArray().size
            at = index
            return bytes
        }
    return logical.indices.map { i ->
            val line = logical[i]
            val visual = byLine[i].orEmpty()
            val top = visual.firstOrNull()?.top ?: 0f
            val bottom = visual.lastOrNull()?.let { it.used - MacMetrics.LINE_SPACING } ?: top
            val start = byteAt(line.start)
            val words = ArrayList<InkWord>()
            for (v in visual) {
                val foot = v.used - MacMetrics.LINE_SPACING
                // An underline is drawn just below its line.
                val level = ink.any { it.top <= foot + UNDER_LINE && it.bottom >= v.top }
                var spots = typeset.words(text, line, v, width)
                if (!level && spots.size > 1) spots = listOf(WordSpot(spots.first().start, spots.last().end, spots.first().left, spots.last().right))
                for (w in spots) words += InkWord(byteAt(w.start).toUInt(), byteAt(w.end).toUInt(),
                    SketchRect(x + w.left, v.top, w.right - w.left, foot - v.top))
            }
        InkParagraph(start.toUInt(), byteAt(line.start + line.text.length).toUInt(), top, bottom + (feet[i] ?: 0f), words)
    }
}

/**
 * Where the note's ink is shown in the column laid out as [layout] (without ink's room), and the room it asks for: null when
 * no stroke on show has a home. [boxes] are the strokes as stored.
 */
internal fun placeInk(typeset: Typeset, note: NoteSnapshot, x: Float, width: Float, layout: DocLayout, boxes: Map<String, SketchRect>,
    feet: Map<Int, Float>, inside: List<InkInside> = emptyList()): InkPlaced? {
    val document = documentOf(note) ?: return null
    val ties = inkTies(note.companionItems).filter { it.blockId == document.id && it.stroke in boxes }
    if (ties.isEmpty() && inside.isEmpty()) return null
    val text = document.text
    val utf16 = Utf16Offsets(text)
    val logical = TextMarkdown.lines(text)
    /** The top left of the character at byte [at], for a mark on it. */
    fun point(at: UInt): Pt {
        val index = utf16.at(at)
        val v = layout.vlines.lastOrNull { it.start <= index } ?: return x to MacMetrics.TEXT_Y
        val spots = typeset.words(text, logical[v.logical], v, width, index)
        val spot = spots.firstOrNull { it.start >= index } ?: spots.lastOrNull()
        return x + (spot?.let { if (it.start >= index) it.left else it.right } ?: 0f) to v.top
    }
    val tied = ties.map { tie ->
        val at = if (tie.room == null) point(tie.at) else 0f to 0f
        InkTied(tie, boxes.getValue(tie.stroke), at.first, at.second)
    }
    val everywhere = listOf(Bounds(-Float.MAX_VALUE, -Float.MAX_VALUE, Float.MAX_VALUE, Float.MAX_VALUE))
    return layoutInk(InkLayoutInput(x, x + width, inkParagraphs(typeset, text, x, width, layout, everywhere, feet), tied, inside))
}

/** A stroke's box as stored, its width included. */
internal fun inkBox(samples: SampleChannels, width: Float, transform: dev.syncr.core.Affine): SketchRect? {
    val bounds = StrokeBounds.placed(samples, transform, 0f) ?: return null
    val x = width / 2 * hypot(transform.a, transform.c).toFloat()
    val y = width / 2 * hypot(transform.b, transform.d).toFloat()
    return SketchRect(bounds.left - x, bounds.top - y, bounds.right - bounds.left + 2 * x, bounds.bottom - bounds.top + 2 * y)
}

private fun SketchRect.moved(dx: Float, dy: Float) = Bounds(x + dx, y + dy, x + dx + width, y + dy + height)
private fun Bounds.meets(o: Bounds, within: Float) =
    left - within < o.right && o.left < right + within && top - within < o.bottom && o.top < bottom + within

/** The strokes the records at the head of history [operation] gave a home: one step takes both. */
internal fun homedBy(note: NoteSnapshot, operation: String): Set<String> = note.companionItems
    .filter { it.head.operationId == operation }.flatMapTo(HashSet()) { (it.body as? CompanionBody.Ink)?.strokes.orEmpty() }

/** Live strokes of the sheet words are on that have no home. */
internal fun untied(note: NoteSnapshot): List<String> {
    val document = documentOf(note) ?: return emptyList()
    val tied = inkTies(note.companionItems).mapTo(HashSet(), InkTie::stroke)
    return note.strokes.filter { !it.tombstone && it.sheetId == document.sheetId && it.id !in tied }.map { it.id }
}
