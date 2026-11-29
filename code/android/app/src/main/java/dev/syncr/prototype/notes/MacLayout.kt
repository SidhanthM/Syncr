package dev.syncr.prototype.notes

import dev.syncr.core.LinkMessage
import dev.syncr.core.layoutTextStamp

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
}
