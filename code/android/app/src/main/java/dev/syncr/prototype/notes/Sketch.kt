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
import dev.syncr.core.SketchEvent
import dev.syncr.core.SketchPartKind
import dev.syncr.core.SketchRect
import dev.syncr.core.SketchRequest
import dev.syncr.core.SketchStroke
import dev.syncr.core.inkPauseMs

/** Room under a paragraph for the sketch hanging from anchor [id]: [height] below the words ending at [end] of [blockId]. */
data class SketchRoom(val id: String, val blockId: String, val end: UInt, val height: Float)

/** What a sketch's caption takes under it. */
private const val CAPTION_ROOM = 160f

/**
 * The room each stored sketch keeps under its paragraph, as it was laid out: [bottomOf] is a stroke's lowest edge where
 * it is stored (null once erased), so a part the owner drags away does not stretch the text apart. A sketch whose text
 * was deleted keeps none and is drawn where it is stored.
 */
fun sketchRooms(note: NoteSnapshot, bottomOf: (String) -> Float?): List<SketchRoom> {
    val items = note.companionItems.filter { !it.tombstone }
    val anchors = items.associate { it.id to ((it.body as? CompanionBody.Anchor)?.target as? AnchorTarget.Text) }
    return items.mapNotNull { item ->
        val body = item.body as? CompanionBody.Sketch ?: return@mapNotNull null
        val text = anchors[body.anchorId]?.takeIf { !it.detached } ?: return@mapNotNull null
        val bottom = body.parts.flatMap { it.strokes }.mapNotNull(bottomOf).maxOrNull() ?: return@mapNotNull null
        SketchRoom(body.anchorId, text.blockId, text.end, body.offsetY + bottom - body.originY + CAPTION_ROOM)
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

    /** The anchor, the sketch's strokes and its record, as one step. */
    private fun body(draft: InkDraft, anchor: AnchorTarget, sheetId: String, id: () -> String): CommandBody {
        fun item(itemId: String, body: CompanionBody) = MarkMutation.SetCompanionItem(CompanionMutation(itemId, Base.Absent, false, body))
        return CommandBody.Marks(listOf(item(draft.anchorId, CompanionBody.Anchor(anchor))) +
            draft.stored.map { MarkMutation.AddStroke(it.markId, sheetId, it.samples, it.brush) } +
            item(id(), checkNotNull(draft.record)))
    }

    /**
     * Removes a sketch as one step of the owner's own history: the strokes of it still on the page, and its record. The
     * record may name strokes since erased (it is never rewritten for that); they are passed over here and in [replay].
     */
    fun remove(note: NoteSnapshot, sketchId: String, id: () -> String): Command? {
        val item = note.companionItems.firstOrNull { it.id == sketchId && !it.tombstone } ?: return null
        val body = item.body as CompanionBody.Sketch
        val anchor = note.companionItems.first { it.id == body.anchorId }
        val named = body.parts.flatMapTo(HashSet()) { it.strokes }
        val strokes = note.strokes.filter { it.id in named && !it.tombstone }
        val marks = strokes.map { MarkMutation.DeleteStroke(it.id, Base.Operation(it.head.operationId)) } +
            MarkMutation.SetCompanionItem(CompanionMutation(item.id, Base.Operation(item.head.operationId), true, body))
        val dependencies = (strokes.map { it.head.operationId } + item.head.operationId + anchor.head.operationId).distinct().sorted()
        return Command(id(), dependencies, CommandBody.Marks(marks))
    }

    /**
     * A stored sketch as the pen plays it again: the record's steps, their parts, their strokes, with the core's pauses.
     * [ink] holds the strokes still on the page; the rest are left out.
     */
    fun replay(body: CompanionBody.Sketch, ink: Map<String, InkPreview>,
        pause: (Float, Float, Float, Float, Boolean, Boolean) -> UInt = ::inkPauseMs): List<PenStroke> {
        val out = ArrayList<PenStroke>()
        body.steps.forEachIndexed { index, step ->
            var newStep = out.isNotEmpty()
            for (part in step.parts.map { body.parts[it.toInt()] }) {
                var inPart = false
                for (stroke in part.strokes.mapNotNull(ink::get)) {
                    val last = out.lastOrNull()?.ink?.channels
                    val delay = if (last == null) 0 else pause(last.x.last(), last.y.last(), stroke.channels.x.first(), stroke.channels.y.first(),
                        part.kind == SketchPartKind.LABEL && inPart, newStep).toInt()
                    out += PenStroke(stroke, delay, index + 1)
                    inPart = true
                    newStep = false
                }
            }
        }
        return out
    }
}
