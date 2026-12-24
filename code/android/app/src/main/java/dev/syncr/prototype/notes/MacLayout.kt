package dev.syncr.prototype.notes

import dev.syncr.core.*

/**
 * Where the Mac put the text lines and cards of the sheet it shows (native pad v1 N.3), read from its `layout` message, to place the phone's
 * own text and cards by. The pad uses it and the notes screen never does. A block's lines apply only to a text block whose words are the ones
 * the Mac laid out ([block] compares their stamps), so a copy that is behind or ahead of the Mac falls back to the phone's own layout for that
 * block until the two agree again.
 */
internal class MacLayout(val message: LinkMessage.Layout) {
    /** A text block's place: where its first glyphs sit, the column's width and its lines. */
    class Block(val x: Float, val width: Float, val lines: LinePlacement)

    /** A card's rectangle, in the Mac's canvas units. */
    class Card(val x: Float, val y: Float, val w: Float, val h: Float)

    val noteId: String get() = message.note
    val sheetId: String get() = message.sheet
    /** Changes whenever the layout does, to tell a scene built from one layout from one built from another. */
    val key: Long = message.hashCode().toLong()

    private val blocks = message.blocks.associateBy { it.id }
    private val cards: Map<String, Card> = message.cards.associate { it.id to Card(it.x.toFloat(), it.y.toFloat(), it.w.toFloat(), it.h.toFloat()) }

    /** The Mac's lines for text block [id] whose words are [text], or null: the Mac has none for it, or laid out other words. */
    fun block(id: String, text: String): Block? {
        val b = blocks[id] ?: return null
        if (b.stamp != layoutTextStamp(text)) return null
        return Block(b.x.toFloat(), b.w.toFloat(), LinePlacement(message.scale.toFloat(), IntArray(b.starts.size) { b.starts[it].toInt() }, FloatArray(b.tops.size) { b.tops[it].toFloat() }))
    }

    fun card(id: String): Card? = cards[id]

    /** Where the Mac shows those of [strokes] that it shows away from where they are stored. Its runs come in ID order. */
    fun inkShifts(strokes: List<InkPreview>): Map<String, Pt> {
        val runs = message.shifts
        if (runs.isEmpty()) return emptyMap()
        return buildMap {
            for (stroke in strokes) {
                if (stroke.sheetId != sheetId) continue
                val i = runs.binarySearchBy(stroke.id) { it.first }
                val run = runs.getOrNull(if (i >= 0) i else -i - 2)?.takeIf { stroke.id <= it.last } ?: continue
                put(stroke.id, run.dx.toFloat() to run.dy.toFloat())
            }
        }
    }

    /**
     * The page to show for the phone's [copy] of the note (null: it has none). A message with a title came by Bluetooth only, where no sync brings
     * the copy up to date: the title and the words are then the Mac's, and text and cards the Mac does not name are gone. Else it is [copy].
     */
    fun page(copy: NoteCopy?): NoteCopy? {
        val title = message.title ?: return copy
        if (copy != null && copy.noteId != noteId) return copy
        val base = copy?.snapshot ?: NoteSnapshot(noteId, title, null, EntityHead("", null), listOf(SheetView(sheetId, "")), emptyList(), 0u, EventCursor("", 0u),
            null, null, emptyList(), emptyList(), kind = NoteKind.NOTE)
        val known = base.textBlocks.associateBy { it.id }
        val words = message.blocks.map { (known[it.id] ?: unknown(it)).copy(text = it.text.orEmpty(), tombstone = false) }
        val items = base.companionItems.filter { it.body !is CompanionBody.MarginNote || it.id in cards }
        return NoteCopy(base.copy(title = title, textBlocks = words, companionItems = items), copy?.samples.orEmpty(), copy?.modifiedAtMs)
    }

    /** A text block the phone has no copy of. Its size and colour are not known here; its lines are the Mac's. */
    private fun unknown(b: LayoutBlock) = TextBlockView(b.id, sheetId, "", EntityHead("", null), if (b.free) TextRole.FREE else TextRole.DOCUMENT,
        b.x.toFloat(), b.tops.firstOrNull()?.toFloat() ?: 0f, Affine(1.0, 0.0, 0.0, 1.0, 0.0, 0.0), b.w.toFloat(), "", TextStyle(BrushSize.MEDIUM, InkColour.INK), false)
}
