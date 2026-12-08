package dev.syncr.prototype.notes

import dev.syncr.core.Affine
import dev.syncr.core.BrushFamily
import dev.syncr.core.ClusterStroke
import dev.syncr.core.SketchRect
import dev.syncr.core.StrokeCluster
import dev.syncr.core.strokeClusters

/** Strokes closer down the page than this are one block of writing, as on the Mac. */
private const val LINE_GAP = 90f

/** Room round the chosen writing in the picture, for the tags. */
private const val TAG_ROOM = 48f

/** The blocks of writing made by these stroke boxes, top to bottom. */
internal fun inkBlocks(boxes: List<Bounds>): List<Bounds> {
    val blocks = ArrayList<Bounds>()
    for (box in boxes.sortedBy { it.top }) {
        val last = blocks.lastOrNull()
        if (last != null && box.top - last.bottom <= LINE_GAP) blocks[blocks.lastIndex] = union(last, box) else blocks += box
    }
    return blocks
}

internal fun union(a: Bounds, b: Bounds) = Bounds(minOf(a.left, b.left), minOf(a.top, b.top), maxOf(a.right, b.right), maxOf(a.bottom, b.bottom))

/**
 * One of the sheet's strokes as it is drawn, in the sheet's units: [box] round it there, the [head] and [author] the note
 * holds for it, whether it is the owner's [own] and not a sketch's, and whether it is [shown] in the picture. One that is
 * not is only something for labels to keep off.
 */
class InkCopy(val preview: InkPreview, val affine: Affine, val box: Bounds, val head: String, val author: String, val own: Boolean,
    val shown: Boolean = true)

/** Handwriting chosen for the companion to mark: [chosen] on the sheet, the sheet's strokes and the page's text column. */
class HandInk(val noteId: String, val sheetId: String, val chosen: Bounds, val strokes: List<InkCopy>, val columnX: Float, val columnWidth: Float,
    /** Where the sheet's origin is on the canvas. */
    val origin: Pt) {
    /** The strokes the picture shows. */
    val pictured get() = strokes.filter { it.shown }

    /** With only the strokes a loop took ([ids]): the others inside its box are not tagged, markable or in the picture. */
    fun only(ids: Set<String>) = HandInk(noteId, sheetId, chosen, strokes.map {
        val taken = it.preview.id in ids
        InkCopy(it.preview, it.affine, it.box, it.head, it.author, it.own && taken, taken)
    }, columnX, columnWidth, origin)
}

/** What a sketch over handwriting sends and keeps, made ahead of the tap. Everything is in the sheet's units. */
class TaggedCrop(val noteId: String, val sheetId: String, val chosen: Bounds, val columnX: Float, val columnWidth: Float,
    val clusters: List<StrokeCluster>,
    /** The strokes in no cluster: the marks' labels keep off them. */
    val obstacles: List<Bounds>,
    /** Each clustered stroke's head when the picture was made: a stroke changed since then stores nothing. */
    val heads: Map<String, String>,
    val png: ByteArray)

internal fun Bounds.sketchRect() = SketchRect(left, top, width, height)

/**
 * The core's numbered clusters of the owner's writing inside what was chosen, and the tagged [picture] of it; null when
 * there is none there. Pure but for [picture]: no note is read and nothing is locked.
 */
internal fun taggedCrop(hand: HandInk, companion: String, picture: (HandInk, Bounds, List<StrokeCluster>) -> ByteArray?,
    cluster: (List<ClusterStroke>, String, SketchRect) -> List<StrokeCluster> = ::strokeClusters): TaggedCrop? {
    val clusters = cluster(hand.strokes.filter { it.own }.map {
        ClusterStroke(it.preview.id, it.author, it.preview.brush.family == BrushFamily.HIGHLIGHTER, it.box.sketchRect())
    }, companion, hand.chosen.sketchRect())
    if (clusters.isEmpty()) return null
    val png = picture(hand, hand.chosen.inflate(TAG_ROOM), clusters) ?: return null
    val marked = clusters.flatMapTo(HashSet()) { it.strokes }
    return TaggedCrop(hand.noteId, hand.sheetId, hand.chosen, hand.columnX, hand.columnWidth, clusters,
        hand.strokes.filter { it.preview.id !in marked }.map { it.box },
        hand.strokes.filter { it.preview.id in marked }.associate { it.preview.id to it.head }, png)
}
