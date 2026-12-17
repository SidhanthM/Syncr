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
import dev.syncr.core.SketchChange
import dev.syncr.core.SketchEvent
import dev.syncr.core.SketchRect
import dev.syncr.core.SketchRequest
import dev.syncr.core.SketchStroke
import dev.syncr.core.decodeSamples
import dev.syncr.core.editSketch
import dev.syncr.core.sketchPinned
import dev.syncr.core.synthesizeSketch

/** Room under a paragraph for the sketch hanging from anchor [id]: [height] below the words ending at [end] of [blockId]. */
data class SketchRoom(val id: String, val blockId: String, val end: UInt, val height: Float)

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
private const val CAPTION_ROOM = 160f

/**
 * The room each stored parametric sketch keeps under its paragraph, directly from its synthesized bounds.
 * Pinned handwriting marks and detached sketches keep no room.
 */
internal fun sketchRooms(note: NoteSnapshot, sketches: List<CachedSketch>): List<SketchRoom> {
    val anchors = note.companionItems.filter { !it.tombstone }
        .associate { it.id to ((it.body as? CompanionBody.Anchor)?.target as? AnchorTarget.Text) }
    return sketches.mapNotNull { s ->
        if (s.pinned) return@mapNotNull null
        val text = anchors[s.anchorId]?.takeIf { !it.detached } ?: return@mapNotNull null
        SketchRoom(s.anchorId, text.blockId, text.end, s.bounds.bottom + CAPTION_ROOM)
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
    companion object {
        /** Marks on handwriting. The anchor height matters only if the model draws a diagram after all: it goes below. */
        fun over(crop: TaggedCrop) = SketchTarget(crop.noteId, crop.sheetId, "", "", 0, 0u, crop.columnX, crop.columnWidth,
            crop.chosen.bottom + 40f, crop.obstacles, crop)
    }
}

/** One stroke the pen plays: the pause before it, then its samples at their own times. [step] counts from 1. */
data class PenStroke(val ink: InkPreview, val delayMs: Int, val step: Int)

/**
 * The sketch the pen is playing. A new one ([replayOf] null) is staged here only: none of it is in the note until the
 * item is whole and has been played. A replay plays strokes the note already holds.
 */
data class PlayingSketch(val key: String, val noteId: String, val anchor: Pt, val strokes: List<PenStroke> = emptyList(),
    val captions: List<String> = emptyList(), val bounds: Bounds? = null, val complete: Boolean = false, val replayOf: String? = null,
    /** The room a new sketch takes under its paragraph, from the moment its size is known. */
    val room: SketchRoom? = null)

/** The core refused the item: nothing of it is kept, and the ask is answered in words. */
class InkRefused(val reason: String) : Exception(reason)

/** An ink item's bytes into staged strokes (the core's [InkSketcher]). One writer; nothing here touches the note. */
internal class InkDraft(val target: SketchTarget, val key: String, val anchorId: String, seed: UInt,
    private val decode: (ByteArray) -> SampleChannels) : AutoCloseable {
    private val sketcher = InkSketcher(SketchRequest(seed, anchorId, target.columnX, target.columnWidth, target.anchorY,
        target.obstacles.map { it.sketchRect() }, target.marks?.clusters.orEmpty()))
    val stored = ArrayList<SketchStroke>()
    var record: CompanionBody? = null
        private set
    var sketch = PlayingSketch(key, target.noteId, target.marks?.chosen?.let { (it.left + it.right) / 2 to (it.top + it.bottom) / 2 }
        ?: (target.columnX to target.anchorY))
        private set

    /** The next bytes, however they are cut. Throws [InkRefused]. */
    fun feed(bytes: ByteArray) = take(sketcher.feed(bytes))

    /** The stream ended whole. Throws [InkRefused] when the item was not. */
    fun finish() {
        take(sketcher.finish())
        if (record == null) throw InkRefused("The item is unfinished")
    }

    private fun take(events: List<SketchEvent>) {
        for (event in events) when (event) {
            is SketchEvent.SkeletonReady -> event.bounds.let {
                sketch = sketch.copy(bounds = Bounds(it.x, it.y, it.x + it.width, it.y + it.height),
                    // Marks sit on what is written: no text makes room for them.
                    room = if (target.marks != null) null else SketchRoom(anchorId, target.blockId, target.end, it.y + it.height - target.anchorY + CAPTION_ROOM))
            }
            is SketchEvent.Step -> { sketch = sketch.copy(captions = sketch.captions + event.caption); add(event.strokes) }
            is SketchEvent.Callout -> add(event.strokes)
            is SketchEvent.Done -> { record = event.record; add(event.strokes); sketch = sketch.copy(complete = true) }
            is SketchEvent.Refused -> throw InkRefused(event.reason)
        }
    }

    private fun add(strokes: List<SketchStroke>) {
        stored += strokes
        sketch = sketch.copy(strokes = sketch.strokes + strokes.map {
            PenStroke(InkPreview(it.markId, target.sheetId, decode(it.samples), it.brush), it.delayMs.toInt(), it.step.toInt())
        })
    }

    override fun close() = sketcher.close()
}

/**
 * The quick hand: strokes in order, each after its pause and at its own sample times (both already twice a natural
 * hand's, from the core). Pure; the view advances it by frame time and not at all while the owner's pen is busy.
 */
class PenPlayback {
    /** Strokes wholly drawn. */
    var drawn = 0
        private set
    /** Milliseconds into stroke [drawn], its pause included. */
    private var into = 0f

    fun advance(strokes: List<PenStroke>, ms: Float) {
        var left = ms
        while (drawn < strokes.size) {
            val total = strokes[drawn].delayMs + strokes[drawn].ink.channels.elapsedMs.last().toFloat()
            if (into + left < total) { into += left; return }
            left -= total - into
            into = 0f
            drawn++
        }
    }

    /** Samples of stroke [drawn] under the pen so far; 0 while it is in the air or there is no such stroke. */
    private fun reached(strokes: List<PenStroke>): Int {
        val next = strokes.getOrNull(drawn) ?: return 0
        val at = into - next.delayMs
        return if (at < 0) 0 else next.ink.channels.elapsedMs.count { it.toFloat() <= at }.coerceAtLeast(1)
    }

    /** The part of the stroke under the pen drawn so far, or null while the pen is in the air. */
    fun partial(strokes: List<PenStroke>): InkPreview? {
        val n = reached(strokes)
        if (n == 0) return null
        val ink = strokes[drawn].ink
        val c = ink.channels
        return ink.copy(channels = SampleChannels(c.x.subList(0, n), c.y.subList(0, n), c.pressure.subList(0, n),
            c.elapsedMs.subList(0, n), c.tilt?.subList(0, n), c.orientation?.subList(0, n)))
    }

    /** Where the pen tip is, in canvas units: leading the line, or crossing from the last stroke (or [anchor]) to the next. */
    fun tip(strokes: List<PenStroke>, anchor: Pt, place: (InkPreview, Int) -> Pt): Pt {
        val rest = strokes.getOrNull(drawn - 1)?.let { place(it.ink, it.ink.channels.x.lastIndex) } ?: anchor
        val next = strokes.getOrNull(drawn) ?: return rest
        val n = reached(strokes)
        if (n > 0) return place(next.ink, n - 1)
        val to = place(next.ink, 0)
        val f = if (next.delayMs > 0) into / next.delayMs else 1f
        return (rest.first + (to.first - rest.first) * f) to (rest.second + (to.second - rest.second) * f)
    }

    /** The caption to show: that of the furthest step the pen has reached (a late callout does not turn it back). */
    fun caption(sketch: PlayingSketch): String? {
        val step = sketch.strokes.take(drawn + 1).maxOfOrNull { it.step } ?: return null
        return sketch.captions.getOrNull(step - 1)
    }

    /** Under reduced motion nothing is played: the whole sketch appears as soon as it is whole. */
    fun finished(sketch: PlayingSketch, reduced: Boolean = false) = sketch.complete && (reduced || drawn >= sketch.strokes.size)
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

    /** Converts a parametric sketch into editable owner strokes at [place], in one undoable step. */
    fun explode(note: NoteSnapshot, sketchId: String, place: Pt, id: () -> String): Command? {
        val item = note.companionItems.firstOrNull { it.id == sketchId && !it.tombstone } ?: return null
        val body = item.body as CompanionBody.Sketch
        val anchor = note.companionItems.first { it.id == body.anchorId }
        val sheet = note.sheets.firstOrNull() ?: return null
        val synth = synthesizeSketch(body, place.first, place.second)
        val marks = synth.strokes.map { MarkMutation.AddStroke(it.markId, sheet.id, it.samples, it.brush) } +
            MarkMutation.SetCompanionItem(CompanionMutation(item.id, Base.Operation(item.head.operationId), true, body))
        val dependencies = listOf(sheet.creationOperationId, item.head.operationId, anchor.head.operationId).distinct().sorted()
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

    /** Synthesizes a stored parametric sketch in-memory for playback at [place], with zero SQLite reads. */
    fun replay(body: CompanionBody.Sketch, sheetId: String, place: Pt = 0f to 0f,
        decode: (ByteArray) -> SampleChannels = ::decodeSamples): List<PenStroke> {
        val synth = runCatching { synthesizeSketch(body, place.first, place.second) }.getOrNull() ?: return emptyList()
        return synth.strokes.map { s ->
            PenStroke(InkPreview(s.markId, sheetId, decode(s.samples), s.brush), s.delayMs.toInt(), s.step.toInt())
        }
    }
}

/** Synthesizes a stored parametric sketch once at anchor-relative `(0, 0)` (or canvas-pinned clusters). */
internal fun synthesizeCachedSketch(id: String, head: String, body: CompanionBody.Sketch, sheetId: String,
    decode: (ByteArray) -> SampleChannels = ::decodeSamples): CachedSketch? {
    val synth = runCatching { synthesizeSketch(body, 0f, 0f) }.getOrNull() ?: return null
    val strokes = synth.strokes.map { InkPreview(sketchStrokeId(id, it), sheetId, decode(it.samples), it.brush) }
    val b = synth.bounds
    return CachedSketch(id, head, body.anchorId, sheetId, Bounds(b.x, b.y, b.x + b.width, b.y + b.height),
        synth.pinned || sketchPinned(body), strokes, synth.captions)
}
