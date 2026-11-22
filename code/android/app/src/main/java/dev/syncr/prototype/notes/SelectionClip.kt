package dev.syncr.prototype.notes

import dev.syncr.core.Affine
import dev.syncr.core.Base
import dev.syncr.core.Brush
import dev.syncr.core.Command
import dev.syncr.core.CommandBody
import dev.syncr.core.MarkMutation
import dev.syncr.core.NoteSnapshot
import dev.syncr.core.SampleChannels
import dev.syncr.core.TextRole
import dev.syncr.core.TextStyle

/** One copied mark: what it is, and where it was, in canvas units. */
sealed interface ClipItem {
    val sheetId: String
    /** Where it lies on the paper, brush radius included. */
    val bounds: Bounds
}

/** A stroke: its samples as stored, its brush, and its transform into canvas space (sheet origin and placement included). */
data class ClipStroke(override val sheetId: String, val samples: SampleChannels, val brush: Brush, val canvas: Affine,
    override val bounds: Bounds) : ClipItem

/** A free text block: its words, width and style, the block's origin where the page shows it (its place on the paper included), and the box it fills. */
data class ClipText(override val sheetId: String, val text: String, val width: Float, val style: TextStyle, val x: Float, val y: Float,
    override val bounds: Bounds) : ClipItem

/** What was copied. Samples, brush, transform and text; nothing else. */
data class Clip(val items: List<ClipItem>) {
    val isEmpty get() = items.isEmpty()
    val bounds: Bounds? get() = Bounds.of(items.flatMap { it.bounds.corners() })
}

/** Syncr's clipboard: in the process, so it survives switching documents, and only here. */
object SelectionClipboard {
    @Volatile var clip: Clip? = null
    val hasContent get() = clip?.isEmpty == false
}

/** What adding a clip's marks to a note stages. */
data class AddPlan(val commands: List<Command>, val skipped: Int)

/**
 * Builds the commands that add a [Clip]'s marks to a note, as copies with fresh ids (paste and duplicate). Strokes and text
 * go in one Marks command; strokes that were moved, scaled or turned get a second command that sets their transform (a mark
 * cannot be added and changed in one command). The caller stages both as one undo step. Pure: [encode] is the core's sample codec.
 */
object SelectionCommands {
    const val MAX_ITEMS = 1024

    /**
     * Copies each item of [clip], moved by [shift], onto [sheetOf] (the sheet it goes on, or null to skip it), under [ids] (one
     * fresh id per item, in order). [placement] is each sheet's place on the paper.
     */
    fun add(note: NoteSnapshot, clip: Clip, shift: Pt, sheetOf: (ClipItem) -> String?, placement: (String) -> Placement,
        ids: List<String>, operation: () -> String, encode: (SampleChannels) -> ByteArray): AddPlan {
        require(ids.size == clip.items.size) { "One id per item" }
        val adds = ArrayList<MarkMutation>(); val transforms = ArrayList<Pair<String, Affine>>()
        val deps = sortedSetOf<String>()
        var skipped = 0
        clip.items.forEachIndexed { i, item ->
            val sheetId = sheetOf(item)
            val sheet = sheetId?.let { id -> note.sheets.firstOrNull { it.id == id } }
            if (sheet == null || !holdsInk(note, sheet.id)) { skipped++; return@forEachIndexed }
            val (px, py) = placement(sheet.id)
            val ox = (sheet.originX + px).toDouble(); val oy = (sheet.originY + py).toDouble()
            deps += sheet.creationOperationId
            when (item) {
                is ClipStroke -> {
                    adds += MarkMutation.AddStroke(ids[i], sheet.id, encode(item.samples), item.brush)
                    val local = compose(translation(-ox, -oy), compose(translation(shift.first.toDouble(), shift.second.toDouble()), item.canvas))
                    if (!isIdentity(local)) transforms += ids[i] to local
                }
                is ClipText -> adds += MarkMutation.AddText(ids[i], sheet.id, TextRole.FREE,
                    (item.x + shift.first - px).toFloat(), (item.y + shift.second - py).toFloat(), item.width, item.text, item.style)
            }
        }
        if (adds.isEmpty()) return AddPlan(emptyList(), skipped)
        val first = Command(operation(), deps.toList(), CommandBody.Marks(adds))
        if (transforms.isEmpty()) return AddPlan(listOf(first), skipped)
        val second = Command(operation(), listOf(first.operationId),
            CommandBody.Marks(transforms.map { (id, affine) -> MarkMutation.TransformStroke(id, Base.Operation(first.operationId), affine) }))
        return AddPlan(listOf(first, second), skipped)
    }

    /** Ink goes on a live page of a note that has a page list, and on the first sheet of one that has none. */
    private fun holdsInk(note: NoteSnapshot, sheetId: String): Boolean =
        if (note.pages.isEmpty()) note.sheets.firstOrNull()?.id == sheetId else note.pages.any { it.sheetId == sheetId && !it.tombstone }
}
