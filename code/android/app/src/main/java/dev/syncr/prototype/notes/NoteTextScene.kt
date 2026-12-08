package dev.syncr.prototype.notes

import dev.syncr.core.AnchorPlace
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
import dev.syncr.core.MarginKind
import dev.syncr.core.MarginLayout
import dev.syncr.core.MarginLine
import dev.syncr.core.MarginPolicy
import dev.syncr.core.MarginState
import dev.syncr.core.MessageWho
import dev.syncr.core.NoteSnapshot
import dev.syncr.core.StrokeShift
import dev.syncr.core.TextBlockView
import dev.syncr.core.TextRole
import dev.syncr.core.layoutMargins
import dev.syncr.core.sketchShifts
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
internal class NoteTextScene(val prims: List<Prim>, val bottom: Float,
    val hits: List<ContentHit> = emptyList(),
    /** Room the document gives its lines beyond the words, by logical line: after answers. */
    val gaps: Map<Int, Float> = emptyMap(), val documentText: String = "",
    /** The rendered task boxes, to flip with a tap (T18). */
    val tasks: List<TaskHit> = emptyList(),
    /** Where each companion item (answer, margin note) is, by ID, to dissolve it in when it arrives. */
    val items: Map<String, ItemBox> = emptyMap(),
    /** The document's visual lines, for a tap on empty paper to find the caret's place. */
    val lines: List<TextLine> = emptyList(),
    /** Where each sketch room's text is now (column left, bottom of what is above it), by anchor ID. */
    val sketchPlaces: Map<String, Pt> = emptyMap(),
    /** The stored sketches' stroke shifts for those places. */
    val shifts: Map<String, Pt> = emptyMap(),
    /** Per logical line of the document, where a new sketch of that paragraph goes: under its words and its sketches. */
    val sketchUnder: List<Float> = emptyList(),
    /** The glyph controls of threads and margin cards. */
    val controls: List<CardControl> = emptyList(),
    /** The right edge of the threads in the margin (0 with none), for the page to reach them. */
    val marginRight: Float = 0f) {
    companion object { val EMPTY = NoteTextScene(emptyList(), 0f) }
}

/** What the title band shows: the title as read (the default stamp humanised) and the quiet line under it. */
internal data class TitleDisplay(val text: String, val meta: String)

/**
 * Builds [NoteTextScene] from a snapshot with the Mac's default geometry (page at x 0, text column x 100, y 260, width
 * block.width - 200; margin cards placed by the core's shared margin layout; see `NoteDetailView.showCompanion`). Pure and read-only: a snapshot
 * in, drawing instructions out. Pictures stored before the companion wrote ink are not shown.
 */
internal class NoteTextSceneBuilder(private val shaper: Shaper, private val margins: (MarginInput) -> MarginLayout = ::layoutMargins,
    private val shiftsFor: (List<CompanionItemView>, List<AnchorPlace>) -> List<StrokeShift> = ::sketchShifts) {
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
     * [folded] (the notes screen only) puts glyph controls on threads and margin cards, and folds those it names; null draws neither.
     * [live] is an answer still arriving, drawn where its thread will be.
     */
    fun build(note: NoteSnapshot, hide: String? = null, title: TitleDisplay? = null, offsets: Map<String, Placement> = emptyMap(), mac: MacLayout? = null,
        sketches: List<SketchRoom> = emptyList(), folded: Set<String>? = null, live: LiveAsk? = null): NoteTextScene {
        val prims = ArrayList<Prim>()
        val controls = ArrayList<CardControl>()
        val hits = ArrayList<ContentHit>()
        var bottom = 0f
        val document = note.textBlocks.firstOrNull { it.role == TextRole.DOCUMENT && !it.tombstone }
        val items = note.companionItems.filter { !it.tombstone }
        val arriving = live?.takeIf { it.noteId == note.noteId && items.none { item -> item.id == it.key } }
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

        // Answers sit under the passage they answer: their height becomes space after that paragraph.
        val logical = TextMarkdown.lines(text)
        fun paragraphOf(end: UInt): Int {
            val at = utf16.at(if (end > 0u) end - 1u else 0u)
            return logical.indexOfLast { it.start <= at }.coerceAtLeast(0)
        }
        val threads = threadsByPassage(items, byId) + listOfNotNull(arriving?.let { liveThread(it, note) })
        fun frame(id: String, body: RichResult, width: Float, summary: String) =
            if (id == arriving?.key) rich.framed(id, body, width, summary, folded = false, pinned = null, writing = true)
            else framed(id, body, width, summary, byId, folded)
        val answerCards = HashMap<Int, MutableList<Triple<String, List<Pair<MessageWho, String>>, RichResult>>>()
        // A thread in the margin takes no room under its paragraph.
        val beside = threads.filter { inMargin(it, byId[it.root]) }.associateByTo(LinkedHashMap()) { it.root }
        val besideIds = beside.keys.toSet()
        val gaps = HashMap<Int, Float>()
        // Sketches come first, straight under the paragraph's words, one under another in the order they were made.
        val sketchRoom = HashMap<Int, Float>()
        val inLine = ArrayList<Triple<String, Int, Float>>()
        for (sketch in sketches.sortedBy { it.id }) if (sketch.blockId == document?.id) {
            val index = paragraphOf(sketch.end)
            val above = sketchRoom[index] ?: 0f
            inLine += Triple(sketch.id, index, above)
            sketchRoom[index] = above + sketch.height
        }
        gaps.putAll(sketchRoom)
        for (thread in threads) {
            if (thread.end == null || thread.root in besideIds) continue
            val index = paragraphOf(thread.end)
            val card = frame(thread.root, rich.thread(thread.messages, 0f, 0f, columnWidth), columnWidth, summary(thread.messages))
            answerCards.getOrPut(index) { ArrayList() } += Triple(thread.root, thread.messages, card)
            gaps[index] = (gaps[index] ?: 0f) + card.height + 40f
        }

        val layout = typeset.document(text, textX, MacMetrics.TEXT_Y, columnWidth, gaps, placed = macDoc?.lines)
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
            var top = layout.logicalBottoms.getOrNull(index)?.plus(16f + (sketchRoom[index] ?: 0f)) ?: continue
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
                card.place(textX, top, prims, controls)
                top += card.height + 40f
            }
        }

        // Margin notes beside their passage: measured here, placed by the core in one
        // call (the same rules and vectors as the Mac; the phone's policy keeps the right lane only).
        fun noteAnchor(item: CompanionItemView?): MarginAnchor {
            val body = item?.body
            val anchor = (if (body is CompanionBody.MarginNote) byId[body.anchorId]?.body else body) as? CompanionBody.Anchor ?: return MarginAnchor.None
            return when (val t = anchor.target) {
                is AnchorTarget.Text -> MarginAnchor.Text(utf16.at(t.start).toUInt())
                is AnchorTarget.Canvas -> MarginAnchor.Canvas(t.y.toFloat())
            }
        }
        val tone = tone(note)
        val marginItems = ArrayList<MarginItem>()
        val marginCards = HashMap<String, RichResult>()
        /** One card of the margin lane: a note's words, a thread, or a note with its replies. */
        fun margin(id: String, noted: CompanionBody.MarginNote?, thread: Thread?) {
            val words = noted?.let { rich.margin(it.text, it.sources, 0f, 0f, tone) }
            val spot = macCards?.card(id)
            // The Mac's card shows the answer only, not the question that began the thread.
            val said = thread?.messages?.let { if (spot != null && words == null && it.size > 1) it.drop(1) else it }
            val replies = said?.let { rich.thread(it, 0f, words?.height ?: 0f, MARGIN_CARD_WIDTH) }
            val body = RichResult(words?.prims.orEmpty() + replies?.prims.orEmpty(), (words?.height ?: 0f) + (replies?.height ?: 0f))
            if (spot != null) {
                // Where the Mac put it: it takes no room in the lanes the phone lays out for the rest.
                prims += body.moved(spot.x, spot.y)
                hits += ContentHit(ContentTarget(id, true), spot.x, spot.y, spot.w, spot.h)
                return
            }
            val card = frame(id, body, MARGIN_CARD_WIDTH, noted?.text ?: summary(thread!!.messages))
            marginCards[id] = card
            // An answer still arriving has no stored anchor yet: it stands beside the end of its passage.
            val beside = if (id == arriving?.key) thread?.end?.let { MarginAnchor.Text(utf16.at(it).toUInt()) } else null
            marginItems += MarginItem(id, beside ?: noteAnchor(byId[id]), card.height)
        }
        for (item in items) {
            val body = drawnNote(item) ?: continue
            margin(item.id, body, beside.remove(item.id))
        }
        for (thread in beside.values) margin(thread.root, null, thread)
        val lanes = if (marginItems.isEmpty()) MarginLayout(emptyList(), 0f) else margins(MarginInput(MarginPolicy.PHONE, textX, if (macDoc != null) textX + columnWidth else pageWidth - 100f, MARGIN_CARD_WIDTH,
            MacMetrics.MARGIN_GAP, MacMetrics.MARGIN_LANE_TOP, MacMetrics.MARGIN_SPACING, MacMetrics.TEXT_Y,
            layout.vlines.map { MarginLine(it.start.toUInt(), it.end.toUInt(), it.top) }, marginItems))
        var marginRight = 0f
        for (spot in lanes.placements) {
            val card = marginCards[spot.id] ?: continue
            card.place(spot.x, spot.y, prims, controls)
            hits += ContentHit(ContentTarget(spot.id, true), spot.x, spot.y, spot.width, spot.height)
            if (spot.id in besideIds) marginRight = max(marginRight, spot.x + spot.width)
        }
        bottom = max(bottom, lanes.bottom)

        val places = HashMap<String, Pt>()
        for ((id, index, above) in inLine) layout.logicalBottoms.getOrNull(index)?.let { places[id] = textX to it + above }

        // Free text blocks: the editor sits at the block's origin, its text 45 units lower.
        for (block in note.textBlocks) {
            if (block.role != TextRole.FREE || block.tombstone) continue
            // A block on a later page sits at its page's place; [offsets] are relative to the text's own origin (page 1).
            val (dx, dy) = offsets[block.sheetId] ?: (0f to 0f)
            val bx = block.originX + block.transform.tx.toFloat() + dx
            val by = block.originY + block.transform.ty.toFloat() + dy
            val free = freeBlock(block, bx, by, macNote, hide, prims, taskHits)
            hits += free.first
            bottom = max(bottom, max(free.second, placeUnder(free.first, sketches, places)))
        }
        val lines = layout.vlines.mapIndexed { i, v ->
            val next = layout.vlines.getOrNull(i + 1)
            // A line the column wraps ends before the space it broke at; the last line of the text claims only its own height.
            val end = if (next != null && next.logical == v.logical) text.substring(v.start, v.end).trimEnd(' ', '\t').length + v.start else v.end
            TextLine(v.start, end, v.top, next?.top ?: v.used)
        }
        return NoteTextScene(prims, bottom + 200f, hits, gaps, text, taskHits, itemBoxes(hits), lines,
            places, shifted(note, places), layout.logicalBottoms.mapIndexed { i, y -> y + (sketchRoom[i] ?: 0f) }, controls, marginRight)
    }

    /**
     * The canvas's text: free blocks wherever they sit, and companion cards beside the box they hang from, placed by the
     * core's shared `layoutCanvasCards` (the Mac runs the same function). No title band, no document column, no margin lanes.
     * A card's anchor is the free block its passage is in, or the canvas box the anchor names; an unknown anchor puts the card
     * at the origin, as the core does. [hide] is a block being edited in the field above the canvas.
     */
    fun buildCanvas(note: NoteSnapshot, hide: String? = null, mac: MacLayout? = null, sketches: List<SketchRoom> = emptyList(),
        folded: Set<String>? = null, live: LiveAsk? = null): NoteTextScene {
        val items = note.companionItems.filter { !it.tombstone }
        val free = note.textBlocks.filter { it.role == TextRole.FREE && !it.tombstone }
        if (free.isEmpty() && items.isEmpty()) return NoteTextScene.EMPTY
        val prims = ArrayList<Prim>()
        val hits = ArrayList<ContentHit>()
        val taskHits = ArrayList<TaskHit>()
        var bottom = 0f
        val boxOf = HashMap<String, ItemBox>()
        val places = HashMap<String, Pt>()
        for (block in free) {
            val x = block.originX + block.transform.tx.toFloat()
            val y = block.originY + block.transform.ty.toFloat()
            val (hit, textBottom) = freeBlock(block, x, y, mac?.takeIf { it.noteId == note.noteId }, hide, prims, taskHits)
            hits += hit
            boxOf[block.id] = ItemBox(hit.x, hit.y, hit.width, hit.height)
            bottom = max(bottom, max(textBottom, placeUnder(hit, sketches, places)))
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
        val tone = tone(note)
        val cards = ArrayList<CanvasCard>()
        val drawn = HashMap<String, RichResult>()
        val replies = items.mapNotNull { it.body as? CompanionBody.ThreadMessage }.groupBy { it.marginId }
            .mapValues { (_, messages) -> messages.sortedBy { it.order }.map { it.who to it.text } }
        for (item in items) {
            val body = drawnNote(item) ?: continue
            val words = rich.margin(body.text, body.sources, 0f, 0f, tone)
            val said = replies[item.id]?.let { rich.thread(it, 0f, words.height, MARGIN_CARD_WIDTH) }
            val whole = if (said == null) words else RichResult(words.prims + said.prims, words.height + said.height)
            val card = framed(item.id, whole, MARGIN_CARD_WIDTH, body.text, byId, folded)
            drawn[item.id] = card
            cards += CanvasCard(item.id, body.anchorId, MARGIN_CARD_WIDTH, card.height)
        }
        // A direct ask's thread hangs from its anchor: one card holding the whole conversation.
        val threadCards = HashMap<String, RichResult>()
        for ((root, said) in replies) {
            if (root in drawn) continue
            val rootBody = byId[root]?.body
            val anchorId = when (rootBody) { is CompanionBody.Anchor -> root; is CompanionBody.MarginNote -> rootBody.anchorId; else -> continue }
            if ((rootBody as? CompanionBody.MarginNote)?.state == MarginState.DISMISSED) continue
            val card = framed(root, rich.thread(said, 0f, 0f, MARGIN_CARD_WIDTH), MARGIN_CARD_WIDTH, summary(said), byId, folded)
            threadCards[root] = card
            cards += CanvasCard(root, anchorId, MARGIN_CARD_WIDTH, card.height)
        }
        val arriving = live?.takeIf { it.noteId == note.noteId && it.key !in byId }
        val box = arriving?.let { boxOf[it.blockId] }
        if (arriving != null && box != null) {
            val said = liveThread(arriving, note).messages
            val card = rich.framed(arriving.key, rich.thread(said, 0f, 0f, MARGIN_CARD_WIDTH), MARGIN_CARD_WIDTH, "", folded = false, pinned = null, writing = true)
            threadCards[arriving.key] = card
            anchors += CardAnchor(LIVE_ANCHOR, box.x, box.y, box.w, box.h)
            cards += CanvasCard(arriving.key, LIVE_ANCHOR, MARGIN_CARD_WIDTH, card.height)
        }
        val controls = ArrayList<CardControl>()
        if (cards.isNotEmpty()) for (spot in layoutCanvasCards(anchors, cards, CARD_GAP)) {
            val card = drawn[spot.id] ?: threadCards[spot.id] ?: continue
            card.place(spot.x, spot.y, prims, controls)
            hits += ContentHit(ContentTarget(spot.id, true), spot.x, spot.y, MARGIN_CARD_WIDTH, card.height)
            bottom = max(bottom, spot.y + card.height)
        }
        return NoteTextScene(prims, bottom, hits, emptyMap(), "", taskHits, itemBoxes(hits), emptyList(), places, shifted(note, places), controls = controls)
    }

    /** Places the sketches of the free block at [box] under it, one under another; returns where the last one ends. */
    private fun placeUnder(box: ContentHit, sketches: List<SketchRoom>, places: MutableMap<String, Pt>): Float {
        var y = box.y + box.height
        for (sketch in sketches.sortedBy { it.id }) if (sketch.blockId == box.target.id) {
            places[sketch.id] = box.x to y
            y += sketch.height
        }
        return y
    }

    private fun shifted(note: NoteSnapshot, places: Map<String, Pt>): Map<String, Pt> =
        if (places.isEmpty()) emptyMap()
        else shiftsFor(note.companionItems, places.map { (id, at) -> AnchorPlace(id, at.first, at.second) }).associate { it.markId to (it.dx to it.dy) }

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

    /**
     * Whether [thread] sits in the margin, from stored data alone, by the Mac's rule: an ask's answer sits under its passage
     * unless it is pinned or a Challenge (it begins with exactly the fixed question); a note that is not an ask is in the
     * margin, its replies with it. A thread hung from a bare anchor, which neither app makes, stays under its passage.
     */
    private fun inMargin(thread: Thread, root: CompanionItemView?): Boolean {
        val note = root?.body as? CompanionBody.MarginNote
        if (note != null && (!isAsk(note) || note.state == MarginState.PINNED)) return true
        return thread.messages.firstOrNull() == MessageWho.YOU to dev.syncr.prototype.companion.PhoneCompanion.CHALLENGE_QUESTION
    }

    private fun isAsk(note: CompanionBody.MarginNote) = note.kind == MarginKind.QUESTION && note.reader == TextCommands.ASK_READER

    /** [body] with the controls of the thread or card [id], when [folded] says the screen has them. */
    private fun framed(id: String, body: RichResult, width: Float, summary: String, byId: Map<String, CompanionItemView>, folded: Set<String>?): RichResult {
        if (folded == null) return body
        val root = byId[id]?.body as? CompanionBody.MarginNote
        return rich.framed(id, body, width, summary, id in folded, root?.let { it.state == MarginState.PINNED })
    }

    /** The one line a folded thread shows: the first answer, and how much more there is. */
    private fun summary(messages: List<Pair<MessageWho, String>>): String {
        val first = (messages.firstOrNull { it.first == MessageWho.COMPANION } ?: messages.firstOrNull())?.second.orEmpty().trim().substringBefore('\n')
        return if (messages.size > 1) "${messages.size - 1} more · $first" else first
    }

    /** The margin note [item] holds, when it is one that is drawn. */
    private fun drawnNote(item: CompanionItemView): CompanionBody.MarginNote? {
        val body = item.body as? CompanionBody.MarginNote ?: return null
        if (body.state == MarginState.DISMISSED) return null
        // An ask's root note is only the thread's header ("Question", read by "You"); its words are the thread.
        if (isAsk(body)) return null
        return body
    }

    /** Where each companion item (answer, margin note) is, by ID. */
    private fun itemBoxes(hits: List<ContentHit>): Map<String, ItemBox> {
        val boxes = HashMap<String, ItemBox>()
        for (h in hits) if (h.target.response) boxes[h.target.id] = ItemBox(h.x, h.y, h.width, h.height)
        return boxes
    }

    private fun tone(note: NoteSnapshot): Tok = when (note.companionSettings?.settings?.colour) {
        InkColour.RED -> Tok.RED
        InkColour.GREEN -> Tok.GREEN
        InkColour.BLUE -> Tok.BLUE
        InkColour.ORANGE -> Tok.ORANGE
        else -> Tok.MUTED
    }

    private class Thread(val root: String, val end: UInt?, val messages: List<Pair<MessageWho, String>>)

    /** An answer still arriving, as the thread it will be: the question, then the words so far. */
    private fun liveThread(live: LiveAsk, note: NoteSnapshot): Thread {
        val text = note.textBlocks.firstOrNull { it.id == live.blockId }?.text.orEmpty()
        val start = nearest(text, live.passage, live.start)
        val end = start?.let { text.substring(0, it + live.passage.length).toByteArray().size.toUInt() }
        return Thread(live.key, end, listOf(MessageWho.YOU to live.question, MessageWho.COMPANION to live.answer.trim().ifEmpty { "…" }))
    }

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
        /** A free block's text sits this far below its origin (where the editor field opens). */
        const val FREE_TEXT_DROP = 45f
        /** Space between a card and its anchor, and between cards, on the canvas. */
        const val CARD_GAP = 40f
        /** The anchor ID, on the canvas, of an answer still arriving. */
        private const val LIVE_ANCHOR = "live"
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
