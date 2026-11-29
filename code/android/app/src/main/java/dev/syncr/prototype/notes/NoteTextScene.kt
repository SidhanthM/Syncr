package dev.syncr.prototype.notes

import dev.syncr.core.AnchorTarget
import dev.syncr.core.CanvasCard
import dev.syncr.core.CardAnchor
import dev.syncr.core.layoutCanvasCards
import dev.syncr.core.CompanionBody
import dev.syncr.core.CompanionItemView
import dev.syncr.core.CompanionSource
import dev.syncr.core.InkColour
import dev.syncr.core.MarginAnchor
import dev.syncr.core.MarginInput
import dev.syncr.core.MarginItem
import dev.syncr.core.MarginItemKind
import dev.syncr.core.MarginKind
import dev.syncr.core.MarginLayout
import dev.syncr.core.MarginLine
import dev.syncr.core.MarginPolicy
import dev.syncr.core.MarginState
import dev.syncr.core.MessageWho
import dev.syncr.core.NoteSnapshot
import dev.syncr.core.PictureDisplayList
import dev.syncr.core.PictureItem
import dev.syncr.core.TextBlockView
import dev.syncr.core.TextRole
import dev.syncr.core.layoutMargins
import kotlin.math.max
import kotlin.math.min

internal data class ItemBox(val x: Float, val y: Float, val w: Float, val h: Float)

internal data class TaskHit(val blockId: String, val line: Int, val x: Float, val y: Float, val w: Float, val h: Float) {
    fun contains(px: Float, py: Float) = px >= x - 8 && px <= x + w + 8 && py >= y - 8 && py <= y + h + 8
}

/** What the canvas draws under the ink for a note's text and companion content, in canvas units. */
data class ContentTarget(val id: String, val response: Boolean)
internal data class ContentHit(val target: ContentTarget, val x: Float, val y: Float, val width: Float, val height: Float) {
    fun contains(px: Float, py: Float) = px >= x && px <= x + width && py >= y && py <= y + height
}
internal class NoteTextScene(val prims: List<Prim>, val pictures: Map<String, PictureDisplayList>, val bottom: Float,
    val hits: List<ContentHit> = emptyList(),
    /** Room the document gives its lines beyond the words, by logical line: after answers, and for picture embeds. */
    val gaps: Map<Int, Float> = emptyMap(), val embeds: Map<Int, Float> = emptyMap(), val documentText: String = "",
    /** The rendered task boxes, to flip with a tap (T18). */
    val tasks: List<TaskHit> = emptyList(),
    /** Where each companion item (answer, margin note, picture) is, by ID, to dissolve it in when it arrives. */
    val items: Map<String, ItemBox> = emptyMap(),
    /** The document's visual lines, for a tap on empty paper to find the caret's place. */
    val lines: List<TextLine> = emptyList()) {
    companion object { val EMPTY = NoteTextScene(emptyList(), emptyMap(), 0f) }
}

/** What the title band shows: the title as read (the default stamp humanised) and the quiet line under it. */
internal data class TitleDisplay(val text: String, val meta: String)

/**
 * Builds [NoteTextScene] from a snapshot with the Mac's default geometry (page at x 0, text column x 100, y 260, width
 * block.width - 200; margin cards placed by the core's shared margin layout; see `NoteDetailView.showCompanion`). Pure and read-only: a snapshot
 * in, drawing instructions out. [pictureOf] decodes a picture's SVG into the core's display list (null if it cannot).
 */
internal class NoteTextSceneBuilder(private val shaper: Shaper, private val margins: (MarginInput) -> MarginLayout = ::layoutMargins,
    private val pictureOf: (String) -> PictureDisplayList?) {
    private val typeset = Typeset(shaper)
    private val rich = RichText(shaper)

    /**
     * The page's title band, drawn only; nothing below it moves (the text column starts at [MacMetrics.TEXT_Y] as on the Mac).
     * A display-size title in ink with tight tracking (cut to one line with an ellipsis), a quiet letter-spaced meta line
     * under it, and a short salmon rule as the only accent.
     */
    private val TITLE_BAND_TOP = 56f

    private fun titleBand(title: String, meta: String, width: Float): List<Prim> {
        val out = ArrayList<Prim>()
        val x = MacMetrics.TEXT_X
        if (title.isNotEmpty()) {
            val size = MacMetrics.PHONE_TITLE_SIZE
            val attr = Attr(size = size, weight = 600, kern = -0.03f)
            val first = shaper.shape(title, listOf(Run(0, title.length, attr)), width).first()
            val shown = if (first.end < title.length) title.substring(0, first.end).trimEnd() + "…" else title
            out += Prim.Text(shown, x, TITLE_BAND_TOP + MacMetrics.ascent(size), attr)
        }
        if (meta.isNotEmpty()) {
            val size = MacMetrics.PHONE_META_SIZE
            out += Prim.Text(meta.uppercase(), x + 2f, 172f, Attr(size = size, weight = 500, tok = Tok.MUTED, kern = 0.1f))
        }
        if (title.isNotEmpty()) out += Prim.Fill(x + 2f, 190f, 72f, 6f, 3f, Tok.ACCENT)
        return out
    }

    /**
     * [hide] is the ID of a text block being edited in the field above the page: its own words are left out, the rest is built as usual.
     * [mac] (the pad only): where the Mac put the lines and cards of the sheet it shows. A text block whose words are the ones the Mac laid out
     * is broken where the Mac broke it and set at the Mac's tops; with the document so placed, a card the Mac placed sits in the Mac's rectangle.
     * Everything else is laid out as without it.
     */
    fun build(note: NoteSnapshot, hide: String? = null, title: TitleDisplay? = null, offsets: Map<String, Placement> = emptyMap(), mac: MacLayout? = null): NoteTextScene {
        val prims = ArrayList<Prim>()
        val hits = ArrayList<ContentHit>()
        val pictures = HashMap<String, PictureDisplayList>()
        var bottom = 0f
        val document = note.textBlocks.firstOrNull { it.role == TextRole.DOCUMENT && !it.tombstone }
        val items = note.companionItems.filter { !it.tombstone }
        if (document == null && items.isEmpty() && note.textBlocks.none { !it.tombstone }) return NoteTextScene.EMPTY

        val pageWidth = document?.width ?: MacMetrics.DEFAULT_PAGE_WIDTH
        val text = document?.text.orEmpty()
        val macNote = mac?.takeIf { it.noteId == note.noteId }
        val macDoc = if (document != null) macNote?.block(document.id, text) else null
        val macCards = if (macDoc != null) macNote else null
        val columnWidth = macDoc?.width ?: max(200f, pageWidth - 200f)
        val textX = macDoc?.x ?: MacMetrics.TEXT_X
        val byId = items.associateBy { it.id }
        val utf16 = Utf16Offsets(text)
        val inlineRatio = if (macDoc != null) min(1f, columnWidth / 1100f) else min(1f, (pageWidth - 200f) / 1100f)

        // Pictures first: an embed line in the text holds the room, else the picture waits in the margin.
        val decoded = HashMap<String, PictureDisplayList>()
        for (item in items) (item.body as? CompanionBody.Picture)?.let { body ->
            pictureOf(body.svg)?.let { decoded[item.id] = it }
        }
        val heights = decoded.mapValues { (_, p) -> PictureGeometry.fittedHeight(p) * inlineRatio }

        // Answers sit under the passage they answer: their height becomes space after that paragraph.
        val logical = TextMarkdown.lines(text)
        // The logical line each picture is embedded at, for the pictures the text embeds.
        val embedAt = decoded.keys.associateWith { id -> logical.indexOfFirst { it.text.trim() == TextCommands.embedLine(id) } }.filterValues { it >= 0 }
        fun paragraphOf(end: UInt): Int {
            val at = utf16.at(if (end > 0u) end - 1u else 0u)
            return logical.indexOfLast { it.start <= at }.coerceAtLeast(0)
        }
        val threads = threadsByPassage(items, byId)
        val answerCards = HashMap<Int, MutableList<Triple<String, List<Pair<MessageWho, String>>, RichResult>>>()
        val gaps = HashMap<Int, Float>()
        for (thread in threads) {
            if (thread.end == null) continue
            val index = paragraphOf(thread.end)
            val card = rich.thread(thread.messages, 0f, 0f, columnWidth)
            answerCards.getOrPut(index) { ArrayList() } += Triple(thread.root, thread.messages, card)
            gaps[index] = (gaps[index] ?: 0f) + card.height + 40f
        }

        val layout = typeset.document(text, textX, MacMetrics.TEXT_Y, columnWidth, heights, gaps, placed = macDoc?.lines)
        if (document != null) {
            prims += titleBand(title?.text ?: note.title, title?.meta.orEmpty(), columnWidth)
        }
        if (document?.id != hide) prims += layout.prims
        bottom = max(bottom, layout.bottom)

        val taskHits = ArrayList<TaskHit>()
        if (document != null) layout.tasks.forEach { taskHits += TaskHit(document.id, it.logical, it.x, it.y, it.w, it.h) }
        if (document != null) for (line in layout.vlines) {
            hits += ContentHit(ContentTarget(document.id, false), textX, line.top, columnWidth, 64f)
        }

        // Answers: under the asked passage, inside the column.
        for ((index, cards) in answerCards) {
            var top = layout.logicalBottoms.getOrNull(index)?.plus(16f) ?: continue
            for ((root, messages, card) in cards) {
                val spot = macCards?.card(root)
                if (spot != null) {
                    // The Mac's card shows the answer only, not the question that began the thread, in its own rectangle.
                    val replies = if (messages.size > 1) rich.thread(messages.drop(1), 0f, 0f, spot.w) else card
                    hits += ContentHit(ContentTarget(root, true), spot.x, spot.y, spot.w, spot.h)
                    prims += replies.moved(spot.x, spot.y)
                    continue
                }
                hits += ContentHit(ContentTarget(root, true), textX, top, columnWidth, card.height)
                prims += card.moved(textX, top)
                top += card.height + 40f
            }
        }

        // Inline pictures at their embed line.
        val placed = HashSet<String>()
        for ((id, picture) in decoded) {
            val index = embedAt[id] ?: continue
            val y = layout.vlines.firstOrNull { it.logical == index }?.top ?: continue
            val spot = macCards?.card(id)
            val width = spot?.w ?: (PICTURE_WIDTH * inlineRatio)
            val at = spot?.y ?: y
            prims += pictureCard(id, picture, spot?.x ?: 170f, at, width, width / PICTURE_WIDTH)
            pictures[id] = picture
            placed += id
            bottom = max(bottom, at + heights.getValue(id))
        }

        // Margin notes beside their passage, then pictures with no embed line: measured here, placed by the core in one
        // call (the same rules and vectors as the Mac; the phone's policy keeps the right lane only).
        fun noteAnchor(item: CompanionItemView): MarginAnchor {
            val anchor = (item.body as? CompanionBody.MarginNote)?.anchorId?.let(byId::get)?.body as? CompanionBody.Anchor ?: return MarginAnchor.None
            return when (val t = anchor.target) {
                is AnchorTarget.Text -> MarginAnchor.Text(utf16.at(t.start).toUInt())
                is AnchorTarget.Canvas -> MarginAnchor.Canvas(t.y.toFloat())
            }
        }
        val tone = tone(note)
        val marginItems = ArrayList<MarginItem>()
        val marginCards = HashMap<String, RichResult>()
        val marginPictures = HashMap<String, PictureDisplayList>()
        val pictureRatio = MARGIN_CARD_WIDTH / PICTURE_WIDTH
        for (item in items) {
            val body = drawnNote(item) ?: continue
            val card = rich.margin(body.text, body.sources, 0f, 0f, tone)
            val spot = macCards?.card(item.id)
            if (spot != null) {
                // Where the Mac put it: it takes no room in the lanes the phone lays out for the rest.
                prims += card.moved(spot.x, spot.y)
                hits += ContentHit(ContentTarget(item.id, true), spot.x, spot.y, spot.w, spot.h)
                continue
            }
            marginCards[item.id] = card
            marginItems += MarginItem(item.id, MarginItemKind.NOTE, noteAnchor(item), card.height)
        }
        for (item in items) {
            val body = item.body as? CompanionBody.Picture ?: continue
            val picture = decoded[item.id] ?: continue
            if (item.id in placed) continue
            val spot = macCards?.card(item.id)
            if (spot != null) {
                prims += pictureCard(item.id, picture, spot.x, spot.y, spot.w, spot.w / PICTURE_WIDTH)
                pictures[item.id] = picture
                bottom = max(bottom, spot.y + spot.h)
                continue
            }
            val end = ((byId[body.anchorId]?.body as? CompanionBody.Anchor)?.target as? AnchorTarget.Text)?.end
            val at = if (end != null) MarginAnchor.Text(utf16.at(if (end > 0u) end - 1u else 0u).toUInt()) else MarginAnchor.None
            marginPictures[item.id] = picture
            marginItems += MarginItem(item.id, MarginItemKind.PICTURE, at, PictureGeometry.fittedHeight(picture) * pictureRatio)
        }
        val lanes = if (marginItems.isEmpty()) MarginLayout(emptyList(), 0f) else margins(MarginInput(MarginPolicy.PHONE, textX, if (macDoc != null) textX + columnWidth else pageWidth - 100f, MARGIN_CARD_WIDTH,
            MacMetrics.MARGIN_GAP, MacMetrics.MARGIN_LANE_TOP, MacMetrics.MARGIN_SPACING, MacMetrics.TEXT_Y,
            layout.vlines.map { MarginLine(it.start.toUInt(), it.end.toUInt(), it.top) }, marginItems))
        for (spot in lanes.placements) {
            val card = marginCards[spot.id]
            if (card != null) {
                prims += card.moved(spot.x, spot.y)
                hits += ContentHit(ContentTarget(spot.id, true), spot.x, spot.y, spot.width, spot.height)
                continue
            }
            val picture = marginPictures[spot.id] ?: continue
            prims += pictureCard(spot.id, picture, 0f, 0f, MARGIN_CARD_WIDTH, pictureRatio).map { it.shifted(spot.x, spot.y) }
            pictures[spot.id] = picture
        }
        bottom = max(bottom, lanes.bottom)

        // Free text blocks: the editor sits at the block's origin, its text 45 units lower.
        for (block in note.textBlocks) {
            if (block.role != TextRole.FREE || block.tombstone) continue
            // A block on a later page sits at its page's place; [offsets] are relative to the text's own origin (page 1).
            val (dx, dy) = offsets[block.sheetId] ?: (0f to 0f)
            val bx = block.originX + block.transform.tx.toFloat() + dx
            val by = block.originY + block.transform.ty.toFloat() + dy
            val free = freeBlock(block, bx, by, macNote, hide, prims, taskHits)
            hits += free.first
            bottom = max(bottom, free.second)
        }
        val embeds = embedAt.entries.associate { (id, index) -> index to heights.getValue(id) }
        val lines = layout.vlines.mapIndexed { i, v ->
            val next = layout.vlines.getOrNull(i + 1)
            // A line the column wraps ends before the space it broke at; the last line of the text claims only its own height.
            val end = if (next != null && next.logical == v.logical) text.substring(v.start, v.end).trimEnd(' ', '\t').length + v.start else v.end
            TextLine(v.start, end, v.top, next?.top ?: v.used)
        }
        return NoteTextScene(prims, pictures, bottom + 200f, hits, gaps, embeds, text, taskHits, itemBoxes(hits, prims), lines)
    }

    /**
     * The canvas's text: free blocks wherever they sit, and companion cards beside the box they hang from, placed by the
     * core's shared `layoutCanvasCards` (the Mac runs the same function). No title band, no document column, no margin lanes.
     * A card's anchor is the free block its passage is in, or the canvas box the anchor names; an unknown anchor puts the card
     * at the origin, as the core does. [hide] is a block being edited in the field above the canvas.
     */
    fun buildCanvas(note: NoteSnapshot, hide: String? = null, mac: MacLayout? = null): NoteTextScene {
        val items = note.companionItems.filter { !it.tombstone }
        val free = note.textBlocks.filter { it.role == TextRole.FREE && !it.tombstone }
        if (free.isEmpty() && items.isEmpty()) return NoteTextScene.EMPTY
        val prims = ArrayList<Prim>()
        val hits = ArrayList<ContentHit>()
        val taskHits = ArrayList<TaskHit>()
        val pictures = HashMap<String, PictureDisplayList>()
        var bottom = 0f
        val boxOf = HashMap<String, ItemBox>()
        for (block in free) {
            val x = block.originX + block.transform.tx.toFloat()
            val y = block.originY + block.transform.ty.toFloat()
            val (hit, textBottom) = freeBlock(block, x, y, mac?.takeIf { it.noteId == note.noteId }, hide, prims, taskHits)
            hits += hit
            boxOf[block.id] = ItemBox(hit.x, hit.y, hit.width, hit.height)
            bottom = max(bottom, textBottom)
        }

        val byId = items.associateBy { it.id }
        val anchors = ArrayList<CardAnchor>()
        for (item in items) {
            val target = (item.body as? CompanionBody.Anchor)?.target ?: continue
            val box = when (target) {
                is AnchorTarget.Text -> boxOf[target.blockId]?.let { floatArrayOf(it.x, it.y, it.w, it.h) }
                is AnchorTarget.Canvas -> floatArrayOf(target.x.toFloat(), target.y.toFloat(), target.width.toFloat(), target.height.toFloat())
            } ?: continue
            anchors += CardAnchor(item.id, box[0], box[1], box[2], box[3])
        }
        fun anchorOf(item: CompanionItemView): String = when (val body = item.body) {
            is CompanionBody.MarginNote -> body.anchorId
            is CompanionBody.Picture -> body.anchorId
            else -> ""
        }

        val tone = tone(note)
        val cards = ArrayList<CanvasCard>()
        val drawn = HashMap<String, RichResult>()
        val drawnPictures = HashMap<String, PictureDisplayList>()
        val pictureRatio = MARGIN_CARD_WIDTH / PICTURE_WIDTH
        for (item in items) {
            val body = drawnNote(item) ?: continue
            val card = rich.margin(body.text, body.sources, 0f, 0f, tone)
            drawn[item.id] = card
            cards += CanvasCard(item.id, anchorOf(item), MARGIN_CARD_WIDTH, card.height)
        }
        for (item in items) {
            val body = item.body as? CompanionBody.Picture ?: continue
            val picture = pictureOf(body.svg) ?: continue
            drawnPictures[item.id] = picture
            cards += CanvasCard(item.id, anchorOf(item), MARGIN_CARD_WIDTH, PictureGeometry.fittedHeight(picture) * pictureRatio)
        }
        // A direct ask's thread hangs from its anchor: one card holding the whole conversation.
        val threadCards = HashMap<String, RichResult>()
        for ((root, messages) in items.mapNotNull { it.body as? CompanionBody.ThreadMessage }.groupBy { it.marginId }) {
            val rootBody = byId[root]?.body
            val anchorId = when (rootBody) { is CompanionBody.Anchor -> root; is CompanionBody.MarginNote -> rootBody.anchorId; else -> continue }
            val card = rich.thread(messages.sortedBy { it.order }.map { it.who to it.text }, 0f, 0f, MARGIN_CARD_WIDTH)
            threadCards[root] = card
            cards += CanvasCard(root, anchorId, MARGIN_CARD_WIDTH, card.height)
        }
        if (cards.isNotEmpty()) for (spot in layoutCanvasCards(anchors, cards, CARD_GAP)) {
            val card = drawn[spot.id] ?: threadCards[spot.id]
            if (card != null) {
                prims += card.moved(spot.x, spot.y)
                hits += ContentHit(ContentTarget(spot.id, true), spot.x, spot.y, MARGIN_CARD_WIDTH, card.height)
                bottom = max(bottom, spot.y + card.height)
                continue
            }
            val picture = drawnPictures[spot.id] ?: continue
            prims += pictureCard(spot.id, picture, 0f, 0f, MARGIN_CARD_WIDTH, pictureRatio).map { it.shifted(spot.x, spot.y) }
            pictures[spot.id] = picture
            bottom = max(bottom, spot.y + PictureGeometry.fittedHeight(picture) * pictureRatio)
        }
        return NoteTextScene(prims, pictures, bottom, hits, emptyMap(), emptyMap(), "", taskHits, itemBoxes(hits, prims), emptyList())
    }

    /**
     * Lays out a free block whose origin is at ([x], [y]), its text [FREE_TEXT_DROP] lower (by the Mac's lines when [mac] has them), adding
     * what it draws (unless it is [hide], being edited) and its task boxes. Returns the block's hit box and the bottom of its text.
     */
    private fun freeBlock(block: TextBlockView, x: Float, y: Float, mac: MacLayout?, hide: String?, prims: MutableList<Prim>,
        tasks: MutableList<TaskHit>): Pair<ContentHit, Float> {
        val placed = mac?.block(block.id, block.text)
        val laid = if (placed != null) typeset.document(block.text, placed.x, y + FREE_TEXT_DROP, placed.width, placed = placed.lines)
            else typeset.document(block.text, x, y + FREE_TEXT_DROP, block.width)
        if (block.id != hide) prims += laid.prims
        laid.tasks.forEach { tasks += TaskHit(block.id, it.logical, it.x, it.y, it.w, it.h) }
        return ContentHit(ContentTarget(block.id, false), x, y + FREE_TEXT_DROP, block.width, max(64f, laid.bottom - y - FREE_TEXT_DROP)) to laid.bottom
    }

    /** The margin note [item] holds, when it is one that is drawn. */
    private fun drawnNote(item: CompanionItemView): CompanionBody.MarginNote? {
        val body = item.body as? CompanionBody.MarginNote ?: return null
        if (body.state == MarginState.DISMISSED) return null
        // An ask's root note is only the thread's header ("Question", read by "You"); its words are the thread.
        if (body.kind == MarginKind.QUESTION && body.reader == TextCommands.ASK_READER) return null
        return body
    }

    /** Where each companion item (answer, margin note, picture) is, by ID. */
    private fun itemBoxes(hits: List<ContentHit>, prims: List<Prim>): Map<String, ItemBox> {
        val boxes = HashMap<String, ItemBox>()
        for (h in hits) if (h.target.response) boxes[h.target.id] = ItemBox(h.x, h.y, h.width, h.height)
        for (p in prims) if (p is Prim.Picture) boxes[p.key] = ItemBox(p.x, p.y, p.w, p.h)
        return boxes
    }

    private fun pictureCard(id: String, picture: PictureDisplayList, x: Float, y: Float, width: Float, ratio: Float): List<Prim> {
        val canvasHeight = (PictureGeometry.fittedHeight(picture) - 200f) * ratio
        val out = ArrayList<Prim>()
        out += Prim.Picture(id, x, y, width, canvasHeight)
        val caption = picture.steps.lastOrNull()?.caption.orEmpty()
        if (caption.isNotEmpty()) out += rich.body(caption, x, y + canvasHeight + 18f * ratio, width, 38f * ratio, Tok.SOFT).prims
        return out
    }

    private fun tone(note: NoteSnapshot): Tok = when (note.companionSettings?.settings?.colour) {
        InkColour.RED -> Tok.RED
        InkColour.GREEN -> Tok.GREEN
        InkColour.BLUE -> Tok.BLUE
        InkColour.ORANGE -> Tok.ORANGE
        else -> Tok.MUTED
    }

    private class Thread(val root: String, val end: UInt?, val messages: List<Pair<MessageWho, String>>)

    /** Thread messages grouped by what they hang from: the margin note's anchor, or an anchor itself. */
    private fun threadsByPassage(items: List<CompanionItemView>, byId: Map<String, CompanionItemView>): List<Thread> {
        val groups = items.mapNotNull { it.body as? CompanionBody.ThreadMessage }.groupBy { it.marginId }
            // A dismissed answer is gone from the page (the Mac does the same), so it can dissolve out.
            .filterKeys { (byId[it]?.body as? CompanionBody.MarginNote)?.state != MarginState.DISMISSED }
        return groups.map { (root, messages) ->
            val rootBody = byId[root]?.body
            val anchor = when (rootBody) {
                is CompanionBody.Anchor -> rootBody
                is CompanionBody.MarginNote -> byId[rootBody.anchorId]?.body as? CompanionBody.Anchor
                else -> null
            }
            val end = (anchor?.target as? AnchorTarget.Text)?.takeIf { !it.detached }?.end
            Thread(root, end, messages.sortedBy { it.order }.map { it.who to it.text })
        }.sortedBy { it.end ?: UInt.MAX_VALUE }
    }

    companion object {
        const val PICTURE_WIDTH = 1100f
        /** A free block's text sits this far below its origin (where the editor field opens). */
        const val FREE_TEXT_DROP = 45f
        /** Space between a card and its anchor, and between cards, on the canvas. */
        const val CARD_GAP = 40f
        /** Margin cards are this wide (`MarginCard.width` on the Mac). */
        const val MARGIN_CARD_WIDTH = 1000f
    }
}

/** UTF-8 byte offsets (what anchors store) to UTF-16 offsets (what lines use). */
internal class Utf16Offsets(private val text: String) {
    private val map: IntArray by lazy {
        val out = IntArray(text.toByteArray().size + 1)
        var bytes = 0
        var i = 0
        while (i < text.length) {
            val cp = text.codePointAt(i)
            val units = Character.charCount(cp)
            val size = when { cp < 0x80 -> 1; cp < 0x800 -> 2; cp < 0x10000 -> 3; else -> 4 }
            for (b in 0 until size) out[bytes + b] = i
            bytes += size
            i += units
        }
        out[bytes] = text.length
        out
    }

    fun at(byte: UInt): Int = if (byte.toInt() in 0 until map.size) map[byte.toInt()] else 0
}

/** The Mac's picture card sizing (`PictureCard.fittedHeight`, `PictureRenderer.bounds`) from the core's display list. */
internal object PictureGeometry {
    /**
     * Fit rectangle: points widened by stroke width, text boxes and the core's own conservative item bounds, 8 units of
     * slack. The Mac also unions glyph boxes it measures; those lie inside the core's character-count bounds, which this
     * uses instead of measuring.
     */
    fun bounds(p: PictureDisplayList): FloatArray {
        var minX = Float.POSITIVE_INFINITY; var minY = Float.POSITIVE_INFINITY
        var maxX = Float.NEGATIVE_INFINITY; var maxY = Float.NEGATIVE_INFINITY
        fun add(x0: Float, y0: Float, x1: Float, y1: Float) { minX = min(minX, x0); minY = min(minY, y0); maxX = max(maxX, x1); maxY = max(maxY, y1) }
        for (item in p.always + p.steps.flatMap { it.items }) when (item) {
            is PictureItem.Polyline -> {
                for (pt in item.points) add(pt.x - item.strokeWidth, pt.y - item.strokeWidth, pt.x + item.strokeWidth, pt.y + item.strokeWidth)
                add(item.bounds.minX, item.bounds.minY, item.bounds.maxX, item.bounds.maxY)
            }
            is PictureItem.Text -> add(item.bounds.minX, item.bounds.minY, item.bounds.maxX, item.bounds.maxY)
        }
        if (minX > maxX) return floatArrayOf(0f, 0f, p.width, p.height)
        return floatArrayOf(minX - 8, minY - 8, maxX + 8, maxY + 8)
    }

    fun fittedHeight(p: PictureDisplayList): Float {
        val b = bounds(p)
        return NoteTextSceneBuilder.PICTURE_WIDTH * (b[3] - b[1]) / max(1f, b[2] - b[0]) + 200f
    }
}
