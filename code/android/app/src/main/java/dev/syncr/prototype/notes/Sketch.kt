package dev.syncr.prototype.notes

import dev.syncr.core.AnchorTarget
import dev.syncr.core.Base
import dev.syncr.core.Command
import dev.syncr.core.CommandBody
import dev.syncr.core.CompanionBody
import dev.syncr.core.CompanionMutation
import dev.syncr.core.InkSketcher
import dev.syncr.core.MarkMutation
import dev.syncr.core.NoteSnapshot
import dev.syncr.core.SampleChannels
import dev.syncr.core.SketchBeat
import dev.syncr.core.SketchChange
import dev.syncr.core.SketchEvent
import dev.syncr.core.SketchRect
import dev.syncr.core.SketchRequest
import dev.syncr.core.SketchStroke
import dev.syncr.core.decodeSamples
import dev.syncr.core.editSketch
import dev.syncr.core.sketchPens
import dev.syncr.core.sketchStarts
import dev.syncr.core.synthesizeSketch

/**
 * The drawing hanging from anchor [id], under the words ending at [end] of [blockId]: it reaches [drawing] below where it
 * stands. [sketch] is the drawing's own item; [answer] is the thread of the words still arriving above one still drawn.
 */
data class SketchRoom(val id: String, val blockId: String, val end: UInt, val drawing: Float, val sketch: String = id,
    val answer: String? = null,
    /** Where its ink starts, right of its column, and how wide it is. */
    val left: Float = 0f, val width: Float = 0f, /** Its strokes, for the small drawing on a folded line. */
    val ink: List<InkPreview> = emptyList()) {
    /** The room it keeps standing without words: itself, its caption and its row, or the one line it folds to. */
    fun alone(folded: Set<String>?): Float = when {
        folded == null -> drawing + CAPTION_ROOM
        sketch in folded -> CardControl.ROW
        else -> drawing + CAPTION_ROOM + CardControl.ROW
    }
}

/** The id a sketch's stroke goes by: the core's [SketchStroke.index] and, for a piece the eraser left, its number. Mark ids hold no colon. */
internal fun sketchStrokeId(sketchId: String, stroke: SketchStroke) =
    "$sketchId:${stroke.index}" + stroke.piece?.let { ".$it" }.orEmpty()

/** The write of one sketch's record. [body] is what it draws from after it, or null when nothing is left and it is removed. */
internal class SketchWrite(val id: String, val body: CompanionBody.Sketch?, val mark: MarkMutation, val dependencies: List<String>)

/** A stored parametric sketch synthesized once in anchor-relative (or canvas-pinned) coordinates. */
internal data class CachedSketch(
    val id: String,
    val head: String,
    val anchorId: String,
    val sheetId: String,
    val bounds: Bounds,
    val pinned: Boolean,
    val strokes: List<InkPreview>,
    val captions: List<String>,
)

/** What a sketch's caption takes under it. */
internal const val CAPTION_ROOM = 160f

/**
 * Where a caption [width] wide begins: under the middle of its drawing, and inside [column] when the drawing is in it, since
 * a narrow drawing at the column's edge would push the words off the page.
 */
internal fun captionLeft(drawing: Bounds, width: Float, column: ClosedFloatingPointRange<Float>?): Float {
    val middle = (drawing.left + drawing.right) / 2
    val left = middle - width / 2
    if (column == null || middle !in column) return left
    return left.coerceIn(minOf(column.start, drawing.left), maxOf(column.endInclusive, drawing.right) - width)
}

/**
 * The room each stored parametric sketch keeps under its paragraph, directly from its synthesized bounds.
 * Pinned handwriting marks keep no room; one whose words are deleted stays where they were.
 */
internal fun sketchRooms(note: NoteSnapshot, sketches: List<CachedSketch>): List<SketchRoom> {
    val anchors = note.companionItems.filter { !it.tombstone }
        .associate { it.id to ((it.body as? CompanionBody.Anchor)?.target as? AnchorTarget.Text) }
    return sketches.mapNotNull { s ->
        if (s.pinned) return@mapNotNull null
        val text = anchors[s.anchorId] ?: return@mapNotNull null
        SketchRoom(s.anchorId, text.blockId, text.end, s.bounds.bottom, s.id, left = s.bounds.left, width = s.bounds.width, ink = s.strokes)
    }
}

/**
 * A sketch's passage ([passage], at UTF-16 offset [start] of block [blockId]) and where its drawing goes, in canvas units.
 * With [marks] it goes on the owner's handwriting instead and hangs from that place on the canvas, with no passage.
 */
data class SketchTarget(val noteId: String, val sheetId: String, val blockId: String, val passage: String, val start: Int,
    /** Where the passage ends, as the UTF-8 offset an anchor stores. */
    val end: UInt,
    val columnX: Float, val columnWidth: Float, val anchorY: Float, val obstacles: List<Bounds> = emptyList(), val marks: TaggedCrop? = null) {
    /** What the core words the ask for and places the drawing by; [seed] and [anchorId] only name the stored record. */
    fun request(seed: UInt = 0u, anchorId: String = "") = SketchRequest(seed, anchorId, columnX, columnWidth, anchorY,
        obstacles.map { it.sketchRect() }, marks?.clusters.orEmpty())

    companion object {
        /** Marks on handwriting, placed by the crop's clusters: they have no use for an anchor height. */
        fun over(crop: TaggedCrop) = SketchTarget(crop.noteId, crop.sheetId, "", "", 0, 0u, crop.columnX, crop.columnWidth,
            crop.chosen.bottom, crop.obstacles, crop)
    }
}

/** One stroke a pen plays: the pause before it, then its samples at their own times. [step] counts from 1; [lane] picks its hand. */
data class PenStroke(val ink: InkPreview, val delayMs: Int, val step: Int, val lane: Int = 0)

/**
 * The sketch the pen is playing. A new one ([replayOf] null) is staged here only: none of it is in the note until the
 * drawing is whole and has been played. A replay plays strokes the note already holds.
 */
data class PlayingSketch(val key: String, val noteId: String, val anchor: Pt, val strokes: List<PenStroke> = emptyList(),
    /** By stage, the first at 0. */
    val captions: List<String> = emptyList(), val bounds: Bounds? = null, val complete: Boolean = false, val replayOf: String? = null,
    /** The room a new sketch takes under its paragraph, from the moment its size is known. */
    val room: SketchRoom? = null,
    /** When a new sketch was asked for, on [System.nanoTime]; null on a replay. */
    val askedNanos: Long? = null,
    /** The lines of the drawing so far, its `SAY`s among them: what a redirect sends. */
    val lines: String = "",
    /** How wide the line under the passage is; 0 when the sketch has no passage (marks on handwriting). */
    val underline: Float = 0f,
    /** The handwriting marks are drawn on; null for a sketch under a passage. */
    val marked: Bounds? = null,
    /** Words come first: the pen waits for the last of them, and nothing of the drawing shows yet. */
    val waits: Boolean = false,
    /** What the answer's first line said it would draw. */
    val brief: String? = null,
    /** The core refused the drawing and words are answering instead. */
    val refused: Boolean = false,
    /** Its command is on the way into the note: too late to stop or redirect. */
    val storing: Boolean = false)

/** The core refused the drawing: nothing of it is kept, and the ask is answered in words. */
class InkRefused(val reason: String) : Exception(reason)

/** A drawing's bytes into staged strokes, line by line (the core's [InkSketcher]). One writer; nothing here touches the note. */
internal class InkDraft(val target: SketchTarget, val key: String, val anchorId: String, seed: UInt,
    private val decode: (ByteArray) -> SampleChannels) : AutoCloseable {
    private val sketcher = InkSketcher(target.request(seed, anchorId))
    val stored = ArrayList<SketchStroke>()
    var record: CompanionBody? = null
        private set
    var sketch = PlayingSketch(key, target.noteId, target.marks?.chosen?.let { (it.left + it.right) / 2 to (it.top + it.bottom) / 2 }
        ?: (target.columnX to target.anchorY), askedNanos = System.nanoTime(),
        underline = if (target.marks == null) target.columnWidth else 0f, marked = target.marks?.chosen,
        // Room for the waiting line, before anything of the drawing is known.
        room = if (target.marks != null) null else SketchRoom(anchorId, target.blockId, target.end, WaitView.ROOM, key))
        private set

    /** The next bytes, however they are cut. Throws [InkRefused]. */
    fun feed(bytes: ByteArray) = take(sketcher.feed(bytes))

    /** The stream ended whole. Throws [InkRefused] when nothing was drawn. */
    fun finish() {
        take(sketcher.finish())
        if (record == null) throw InkRefused("The drawing is unfinished")
    }

    private fun take(events: List<SketchEvent>) {
        for (event in events) when (event) {
            is SketchEvent.Say -> sketch = sketch.copy(captions = sketch.captions + event.caption, lines = sketch.lines + "SAY ${event.caption}\n")
            is SketchEvent.Drawn -> {
                sketch = sketch.copy(lines = sketch.lines + event.line + "\n")
                add(event.strokes)
            }
            is SketchEvent.Room -> event.bounds.let {
                sketch = sketch.copy(bounds = Bounds(it.x, it.y, it.x + it.width, it.y + it.height),
                    // Marks sit on what is written: no text makes room for them.
                    room = if (target.marks != null) null else SketchRoom(anchorId, target.blockId, target.end, it.y + it.height - target.anchorY, key))
            }
            is SketchEvent.Done -> { record = event.record; sketch = sketch.copy(complete = true) }
            is SketchEvent.Refused -> throw InkRefused(event.reason)
        }
    }

    private fun add(strokes: List<SketchStroke>) {
        stored += strokes
        sketch = sketch.copy(strokes = sketch.strokes + strokes.map {
            PenStroke(InkPreview(it.markId, target.sheetId, decode(it.samples), it.brush), it.delayMs.toInt(), it.step.toInt(), it.lane.toInt())
        })
    }

    override fun close() = sketcher.close()
}

/** Pens for sketches that start playing from now on, 1 to 3; null takes the core's. Set only by the debug hook. */
@Volatile internal var sketchPenOverride: Int? = null

/**
 * The quick hands: each stroke's pause begins when the core says ([sketchStarts]), then it is drawn at its own sample
 * times (both already twice a natural hand's). The view advances the clock by frame time and not at all while the
 * owner's pen is busy.
 */
class PenPlayback(private val wanted: Int? = sketchPenOverride) {
    /** The core's number of hands, or the debug choice. */
    val pens: UInt by lazy { wanted?.toUInt() ?: sketchPens() }
    /** Milliseconds played. */
    private var clock = 0f
    /** Per stroke taken in so far: when it arrived on the clock, and when its pause begins. */
    private val arrived = ArrayList<UInt>()
    private var starts = emptyList<UInt>()
    /** The caption last shown. */
    private var line: String? = null
    /** Strokes taken in so far. */
    val seen get() = arrived.size

    /** Takes in the strokes that have arrived since the last call, then moves the clock on by [ms]; neither while [held]. */
    fun advance(strokes: List<PenStroke>, ms: Float, held: Boolean = false) {
        if (held) return
        if (strokes.size > seen) {
            repeat(strokes.size - seen) { arrived += clock.toUInt() }
            starts = sketchStarts(strokes.mapIndexed { i, s ->
                SketchBeat(s.lane.toUInt(), s.step.toUInt(), s.delayMs.toUInt(), s.ink.channels.elapsedMs.last(), arrived[i])
            }, pens)
        }
        clock += ms
    }

    private fun started(i: Int) = i < seen && clock >= starts[i].toFloat()

    /** Stroke [i] is wholly drawn. The done ones are not always the first ones. */
    fun done(strokes: List<PenStroke>, i: Int) =
        i < seen && clock >= starts[i].toFloat() + strokes[i].delayMs + strokes[i].ink.channels.elapsedMs.last().toFloat()

    fun allDone(strokes: List<PenStroke>) = strokes.indices.all { done(strokes, it) }

    /** Samples of started stroke [i] under its pen so far; 0 during its pause. */
    private fun reached(stroke: PenStroke, i: Int): Int {
        val at = clock - starts[i].toFloat() - stroke.delayMs
        return if (at < 0) 0 else stroke.ink.channels.elapsedMs.count { it.toFloat() <= at }.coerceAtLeast(1)
    }

    /** The parts drawn so far of the strokes under a pen now. */
    fun partials(strokes: List<PenStroke>): List<InkPreview> = strokes.indices.mapNotNull { i ->
        if (!started(i) || done(strokes, i)) return@mapNotNull null
        val n = reached(strokes[i], i)
        if (n == 0) return@mapNotNull null
        val ink = strokes[i].ink
        val c = ink.channels
        ink.copy(channels = SampleChannels(c.x.subList(0, n), c.y.subList(0, n), c.pressure.subList(0, n),
            c.elapsedMs.subList(0, n), c.tilt?.subList(0, n), c.orientation?.subList(0, n)))
    }

    /**
     * Where each busy hand's tip is, in canvas units: leading its line, crossing to the next one during its pause, or
     * resting where its last one ended. While more may arrive ([complete] false) a hand with nothing to do rests too.
     * Before any stroke, one tip waits at [anchor].
     */
    fun tips(strokes: List<PenStroke>, anchor: Pt, complete: Boolean, place: (InkPreview, Int) -> Pt): List<Pt> {
        fun hand(i: Int) = strokes[i].lane % pens.toInt()
        fun end(ink: InkPreview) = place(ink, ink.channels.x.lastIndex)
        // Each hand's latest started stroke, and the one before it.
        val now = LinkedHashMap<Int, Int>()
        val before = HashMap<Int, Int>()
        for (i in strokes.indices) if (started(i)) now.put(hand(i), i)?.let { before[hand(i)] = it }
        if (now.isEmpty()) return listOf(anchor)
        val busy = if (complete) strokes.indices.filterNot { done(strokes, it) }.mapTo(HashSet(), ::hand) else null
        return now.filterKeys { busy == null || it in busy }.map { (h, i) ->
            val stroke = strokes[i]
            val n = reached(stroke, i)
            if (done(strokes, i)) end(stroke.ink)
            else if (n > 0) place(stroke.ink, n - 1)
            else {
                val to = place(stroke.ink, 0)
                // The first hand sets out from the anchor; another appears where its first line starts.
                val from = before[h]?.let { end(strokes[it].ink) } ?: if (i == 0) anchor else to
                val f = if (stroke.delayMs > 0) (clock - starts[i].toFloat()) / stroke.delayMs else 1f
                (from.first + (to.first - from.first) * f) to (from.second + (to.second - from.second) * f)
            }
        }
    }

    /** The caption to show: that of the highest step any started stroke belongs to, or the last one shown until it arrives. */
    fun caption(sketch: PlayingSketch): String? {
        val step = sketch.strokes.filterIndexed { i, _ -> started(i) }.maxOfOrNull { it.step } ?: return null
        sketch.captions.getOrNull(step - 1)?.let { line = it }
        return line
    }

    /** Under reduced motion nothing is played: the whole sketch appears as soon as it is whole. */
    fun finished(sketch: PlayingSketch, reduced: Boolean = false) = sketch.complete && (reduced || allDone(sketch.strokes))
}

internal object SketchCommands {
    /** The one command that stores a finished sketch: its anchor on the passage, its strokes and its record. */
    fun keep(note: NoteSnapshot, draft: InkDraft, id: () -> String): Command {
        val target = draft.target
        target.marks?.let { return keepMarks(note, draft, it, id) }
        val block = note.textBlocks.firstOrNull { it.id == target.blockId && !it.tombstone }
        val start = block?.text?.let { nearest(it, target.passage, target.start) }
        require(block != null && start != null) { "The passage changed while it was being drawn. Nothing was saved." }
        val sheet = note.sheets.first { it.id == target.sheetId }
        val from = block.text.substring(0, start).toByteArray().size.toUInt()
        val anchor = AnchorTarget.Text(block.id, from, from + target.passage.toByteArray().size.toUInt(), false)
        return Command(id(), listOf(sheet.creationOperationId, block.head.operationId).distinct().sorted(), body(draft, anchor, sheet.id, id))
    }

    /** Marks on handwriting hang from the place that was chosen, if every stroke of the picture's clusters is still as it was. */
    private fun keepMarks(note: NoteSnapshot, draft: InkDraft, crop: TaggedCrop, id: () -> String): Command {
        val now = note.strokes.filter { !it.tombstone }.associate { it.id to it.head.operationId }
        require(crop.clusters.all { c -> c.strokes.all { now[it] != null && now[it] == crop.heads[it] } }) {
            "The handwriting changed while it was being marked. Nothing was saved."
        }
        val sheet = note.sheets.first { it.id == crop.sheetId }
        val box = crop.chosen
        val anchor = AnchorTarget.Canvas(sheet.id, box.left.toDouble(), box.top.toDouble(), box.width.toDouble(), box.height.toDouble())
        return Command(id(), listOf(sheet.creationOperationId), body(draft, anchor, sheet.id, id))
    }

    /** The anchor and the compact parametric sketch record, zero raw strokes in s.strokes. */
    private fun body(draft: InkDraft, anchor: AnchorTarget, @Suppress("UNUSED_PARAMETER") sheetId: String, id: () -> String): CommandBody {
        fun item(itemId: String, body: CompanionBody) = MarkMutation.SetCompanionItem(CompanionMutation(itemId, Base.Absent, false, body))
        return CommandBody.Marks(listOf(
            item(draft.anchorId, CompanionBody.Anchor(anchor)),
            item(id(), checkNotNull(draft.record)),
        ))
    }

    /** Removes a parametric sketch in one single-mutation undoable step. */
    fun remove(note: NoteSnapshot, sketchId: String, id: () -> String): Command? {
        val item = note.companionItems.firstOrNull { it.id == sketchId && !it.tombstone } ?: return null
        val body = item.body as CompanionBody.Sketch
        val anchor = note.companionItems.first { it.id == body.anchorId }
        val marks = listOf(MarkMutation.SetCompanionItem(CompanionMutation(item.id, Base.Operation(item.head.operationId), true, body)))
        val dependencies = listOf(item.head.operationId, anchor.head.operationId).distinct().sorted()
        return Command(id(), dependencies, CommandBody.Marks(marks))
    }

    /**
     * The owner's [changes] to the strokes a sketch standing at [place] draws, written into its record; null when they
     * make none. A record left drawing nothing is removed.
     */
    fun edit(note: NoteSnapshot, sketchId: String, place: Pt, changes: (SketchStroke) -> List<SketchChange>): SketchWrite? {
        val item = note.companionItems.firstOrNull { it.id == sketchId && !it.tombstone } ?: return null
        val body = item.body as? CompanionBody.Sketch ?: return null
        val anchor = note.companionItems.first { it.id == body.anchorId }
        val all = synthesizeSketch(body, place.first, place.second).strokes.flatMap(changes)
        if (all.isEmpty()) return null
        val next = editSketch(body, place.first, place.second, all) as CompanionBody.Sketch
        val gone = synthesizeSketch(next, 0f, 0f).strokes.isEmpty()
        val mark = MarkMutation.SetCompanionItem(CompanionMutation(item.id, Base.Operation(item.head.operationId), gone, if (gone) body else next))
        return SketchWrite(item.id, next.takeUnless { gone }, mark, listOf(item.head.operationId, anchor.head.operationId))
    }

    /** A stored sketch's strokes and captions, synthesized in memory for playback at [place], with zero SQLite reads. */
    fun replay(body: CompanionBody.Sketch, sheetId: String, place: Pt = 0f to 0f,
        decode: (ByteArray) -> SampleChannels = ::decodeSamples): Pair<List<PenStroke>, List<String>>? {
        val synth = runCatching { synthesizeSketch(body, place.first, place.second) }.getOrNull() ?: return null
        return synth.strokes.map { s ->
            PenStroke(InkPreview(s.markId, sheetId, decode(s.samples), s.brush), s.delayMs.toInt(), s.step.toInt(), s.lane.toInt())
        } to synth.captions
    }
}

/** Synthesizes a stored parametric sketch once at anchor-relative `(0, 0)` (or canvas-pinned clusters). */
internal fun synthesizeCachedSketch(id: String, head: String, body: CompanionBody.Sketch, sheetId: String,
    decode: (ByteArray) -> SampleChannels = ::decodeSamples): CachedSketch? {
    val synth = runCatching { synthesizeSketch(body, 0f, 0f) }.getOrNull() ?: return null
    val strokes = synth.strokes.map { InkPreview(sketchStrokeId(id, it), sheetId, decode(it.samples), it.brush) }
    val b = synth.bounds
    return CachedSketch(id, head, body.anchorId, sheetId, Bounds(b.x, b.y, b.x + b.width, b.y + b.height),
        body.pinned, strokes, synth.captions)
}
