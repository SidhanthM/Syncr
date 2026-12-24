package dev.syncr.prototype.notes

import dev.syncr.core.InkInside
import dev.syncr.core.companionAnswers
import dev.syncr.core.asideBox
import dev.syncr.core.Standing
import dev.syncr.core.InkWord
import dev.syncr.core.InkParagraph
import dev.syncr.core.AsideSide
import dev.syncr.core.AsideBoxInput
import dev.syncr.core.SketchRect
import dev.syncr.core.Began
import dev.syncr.core.AnchorTarget
import dev.syncr.core.CanvasCard
import dev.syncr.core.CardAnchor
import dev.syncr.core.layoutCanvasCards
import dev.syncr.core.CompanionBody
import dev.syncr.core.CompanionItemView
import dev.syncr.core.CompanionMode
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
import dev.syncr.core.TextBlockView
import dev.syncr.core.TextRole
import dev.syncr.core.ThreadView
import dev.syncr.core.companionThreads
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
    /** Per logical line of the document, where a new sketch of that paragraph goes: under its words and its sketches. */
    val sketchUnder: List<Float> = emptyList(),
    /** The glyph controls of threads and margin cards. */
    val controls: List<CardControl> = emptyList(),
    /** The right edge of the threads in the margin (0 with none), for the page to reach them. */
    val marginRight: Float = 0f,
    /** How far left of the column anything dragged stands. */
    val marginLeft: Float = 0f,
    /** The anchors of drawings that stand under words as one answer, which carries their row and needs no caption. */
    val joined: Set<String> = emptySet(),
    /** The drawings folded away. */
    val wait: Wait? = null,
    val foldedDrawings: Set<String> = emptySet(),
    /** The answers that can be dragged, where they stand now. */
    val answers: List<AnswerBox> = emptyList(),
    /** What a drop needs to know of the page; null without a document block. */
    val drops: DropPage? = null,
    /** Where each stroke with a home is shown, away from where it is stored. */
    val inkShifts: Map<String, Pt> = emptyMap(),
    /** The blank lines under a drawing, by logical line: the caret goes to the first line below them. */
    val inkCovered: Set<Int> = emptySet(),
    /** Of [gaps], what answers and pictures take: the foot of its paragraph for ink. */
    val inkFeet: Map<Int, Float> = emptyMap()) {
    companion object { val EMPTY = NoteTextScene(emptyList(), 0f) }
}

/** What the title band shows: the title as read (the default stamp humanised) and the quiet line under it. */
internal data class TitleDisplay(val text: String, val meta: String,
    /** Canvas units the control at the right end of the title's row takes: the title is cut before them. */
    val taken: Float = 0f)

/**
 * Builds [NoteTextScene] from a snapshot with the Mac's default geometry (page at x 0, text column x 100, y 260, width
 * block.width - 200; margin cards placed by the core's shared margin layout; see `NoteDetailView.showCompanion`). Pure and read-only: a snapshot
 * in, drawing instructions out. Pictures stored before the companion wrote ink are not shown.
 */
internal class NoteTextSceneBuilder(private val shaper: Shaper, private val margins: (MarginInput) -> MarginLayout = ::layoutMargins) {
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
     * [folded] (the notes screen only) puts a row of buttons under answers, and folds those it names; null draws neither.
     * [live] is an answer still arriving, drawn where its thread will be. [rows] are the answers whose buttons show now
     * (null: all of them); the others keep the room. [syncr] is the companion's author in this note. [ink] is the box of
     * each stroke as stored, for those with a home to be placed by the words.
     */
    fun build(note: NoteSnapshot, hide: String? = null, title: TitleDisplay? = null, mac: MacLayout? = null,
        sketches: List<SketchRoom> = emptyList(), folded: Set<String>? = null, live: LiveAsk? = null,
        rows: Set<String>? = null, syncr: String? = null, ink: Map<String, SketchRect> = emptyMap()): NoteTextScene {
        val prims = ArrayList<Prim>()
        val controls = ArrayList<CardControl>()
        val hits = ArrayList<ContentHit>()
        var bottom = 0f
        val document = note.textBlocks.firstOrNull { it.role == TextRole.DOCUMENT && !it.tombstone }
        val items = note.companionItems.filter { !it.tombstone }
        val arriving = live?.takeIf { it.noteId == note.noteId && items.none { item -> item.id == it.key } && (it.stopped == null || it.stopped == note.written()) }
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
        val views = companionThreads(items)
        val asks = views.filter { it.isAsk }.map { it.rootId }.toSet()
        val threads = threads(views, arriving, note, byId)
        val frames = Frames(note, byId, folded, rows)
        val answerCards = HashMap<Int, MutableList<Card>>()
        // A thread in the margin takes no room under its paragraph.
        // A dragged answer stands where the core says, outside the run of the text.
        val answerViews = companionAnswers(items)
        val aside = answerViews.filter { it.stand is Standing.Aside }.associateBy { it.anchorId }
        fun anchorOf(id: String) = when (val body = byId[id]?.body) {
            is CompanionBody.MarginNote -> body.anchorId
            is CompanionBody.Sketch -> body.anchorId
            else -> null
        }
        val away = threads.filter { !it.writing && anchorOf(it.root) in aside }.associateBy { anchorOf(it.root)!! }
        val awayRoots = away.values.map { it.root }.toSet()
        val beside = threads.filter { it.inMargin && it.root !in awayRoots }.associateByTo(LinkedHashMap()) { it.root }
        val besideIds = beside.keys.toSet()
        val gaps = HashMap<Int, Float>()
        // The drawing of an answer in words stands under them: the two hang from one anchor.
        val under = threads.filter { it.end != null && it.root !in besideIds && it.root !in awayRoots }.mapNotNull { thread ->
            val anchor = (byId[thread.root]?.body as? CompanionBody.MarginNote)?.anchorId
            sketches.firstOrNull { it.blockId == document?.id && (it.answer == thread.root || it.id == anchor) }?.let { thread.root to it }
        }.toMap()
        val joined = under.values.map { it.id }.toSet()
        // Drawings on their own come first, straight under the paragraph's words, one under another in the order they were made.
        val sketchRoom = HashMap<Int, Float>()
        val inLine = ArrayList<Triple<String, Int, Float>>()
        for (sketch in sketches.sortedBy { it.id }) if (sketch.blockId == document?.id && sketch.id !in joined && sketch.id !in aside) {
            val index = paragraphOf(sketch.end)
            val above = sketchRoom[index] ?: 0f
            inLine += Triple(sketch.id, index, above)
            sketchRoom[index] = above + sketch.alone(folded)
        }
        gaps.putAll(sketchRoom)
        // A dragged answer as it looks where it stands: no buttons, its drawing under its words.
        val stood = aside.values.mapNotNull { view ->
            val sketch = sketches.firstOrNull { it.id == view.anchorId }
            val thread = away[view.anchorId]
            val id = thread?.root ?: sketch?.sketch ?: return@mapNotNull null
            val width = asideWidth(sketch)
            val card = thread?.let { frames.card(it, said(it, width), width, "", sketch, bare = true) }
            val height = card?.drawn?.height ?: sketch?.drawing ?: return@mapNotNull null
            Stood(id, view.anchorId, view.stand as Standing.Aside, (view.by as? AnchorTarget.Text)?.end, width, height, card, sketch, thread)
        }
        for (thread in threads) {
            if (thread.end == null || thread.root in besideIds || thread.root in awayRoots) continue
            val index = paragraphOf(thread.end)
            val card = frames.card(thread, said(thread, columnWidth), columnWidth, summary(thread.messages), under[thread.root])
            answerCards.getOrPut(index) { ArrayList() } += card
            gaps[index] = (gaps[index] ?: 0f) + card.drawn.height + 40f
        }

        var layout = typeset.document(text, textX, MacMetrics.TEXT_Y, columnWidth, gaps, placed = macDoc?.lines)
        // Ink keeps its words: a drawing's room is a gap after its paragraph. In Tablet mode the Mac places the ink.
        // A failure here leaves the ink where it is stored, never the page without its words.
        val feet: Map<Int, Float> = HashMap(gaps)
        fun stoodBox(it: Stood, page: DocLayout): SketchRect {
            val byTop = if (it.end == null) 0f else page.vlines.lastOrNull { line -> line.start < utf16.at(it.end).coerceAtLeast(1) }?.top ?: 0f
            return asideBox(AsideBoxInput(it.stand.side, it.stand.x, it.stand.y, textX, textX + columnWidth, byTop, it.width, it.height))
        }
        // Put down in the text it has its own room there, as the owner's ink has, made from the page without ink's.
        val inside = stood.filter { it.stand.side == AsideSide.INSIDE && it.end != null }
            .associate { it.anchor to InkInside(it.anchor, it.end!!, stoodBox(it, layout)) }
        val placedInk = if ((ink.isEmpty() && inside.isEmpty()) || macDoc != null) null
            else runCatching { placeInk(typeset, note, textX, columnWidth, layout, ink, feet, inside.values.toList()) }.getOrNull()
        if (placedInk != null && placedInk.rooms.any { it > 0.01f }) {
            placedInk.rooms.forEachIndexed { i, room -> if (room > 0.01f) gaps[i] = (gaps[i] ?: 0f) + room }
            layout = typeset.document(text, textX, MacMetrics.TEXT_Y, columnWidth, gaps)
        }
        if (document != null) {
            val shown = title?.text ?: note.title
            prims += titleBand(shown, title?.meta.orEmpty(), max(1f, columnWidth - (title?.taken ?: 0f)))
            // Touching the title renames the note.
            if (folded != null && shown.isNotEmpty()) controls += CardControl("title", CardAction.RENAME,
                textX + columnWidth / 2, (TITLE_BAND_TOP + 190f) / 2, w = columnWidth, h = 190f - TITLE_BAND_TOP, said = shown)
        }
        if (document?.id != hide) prims += layout.prims
        bottom = max(bottom, layout.bottom)

        val taskHits = ArrayList<TaskHit>()
        if (document != null) layout.tasks.forEach { taskHits += TaskHit(document.id, it.logical, it.x, it.y, it.w, it.h) }
        if (document != null) for (line in layout.vlines) {
            hits += ContentHit(ContentTarget(document.id, false), textX, line.top, columnWidth, 64f)
        }

        var wait: Wait? = null
        val answers = ArrayList<AnswerBox>()
        /** The answer of [anchor] as it looks dragged: its words set to the dragged width, its drawing under them. */
        fun box(id: String, anchor: String, x: Float, y: Float, stored: Boolean, taken: Float, sketch: SketchRoom?, thread: Thread?) {
            val width = asideWidth(sketch)
            val words = thread?.let { rich.thread(it.messages, 0f, 0f, width) }
            val drawingTop = words?.let { it.height + JOIN_GAP } ?: 0f
            answers += AnswerBox(id, anchor, x, y, width, drawingTop + (sketch?.drawing ?: 0f), stored, taken, words?.prims.orEmpty(),
                sketch?.sketch, sketch?.left ?: 0f, drawingTop)
        }
        // Answers: under the asked passage, inside the column.
        val places = HashMap<String, Pt>()
        for ((index, cards) in answerCards) {
            var top = layout.logicalBottoms.getOrNull(index)?.plus(16f + (sketchRoom[index] ?: 0f)) ?: continue
            for (card in cards) {
                val spot = macCards?.card(card.root)
                if (spot != null) {
                    // The Mac's card, in its own rectangle.
                    val replies = rich.thread(card.messages, 0f, 0f, spot.w)
                    hits += ContentHit(ContentTarget(card.root, true), spot.x, spot.y, spot.w, spot.h)
                    prims += replies.moved(spot.x, spot.y)
                    card.room?.let { places[it.id] = spot.x to spot.y + replies.height + JOIN_GAP }
                    continue
                }
                hits += ContentHit(ContentTarget(card.root, true), textX, top, columnWidth, card.drawn.height)
                card.drawn.place(textX, top, prims, controls)
                val anchor = anchorOf(card.root)
                if (folded != null && anchor != null && card.waitTop == null && card.root !in folded) box(card.root, anchor, textX, top, false, card.drawn.height,
                    card.room ?: sketches.firstOrNull { it.id == anchor }, threads.firstOrNull { it.root == card.root })
                if (card.waitTop != null && arriving != null) {
                    val at = top + card.waitTop
                    wait = Wait(card.root, askedBoxes(arriving, text, layout, textX), false, textX, at + WaitView.TEXT, columnWidth)
                    // Touching the line stops it, as its button does.
                    controls += CardControl(card.root, CardAction.STOP, textX + columnWidth / 2, at + WaitView.ROOM / 2,
                        w = columnWidth, h = WaitView.ROOM, quiet = true)
                }
                card.room?.let { places[it.id] = textX to top + card.drawingAt }
                top += card.drawn.height + 40f
            }
        }

        // Dragged: beside the text nothing is pushed by it; in the text the core has made room, and says how far it moved.
        var asideLeft = 0f
        var asideRight = 0f
        for (it in stood) {
            val at = inside[it.anchor]?.rect?.let { rect ->
                val moved = placedInk?.shifts?.firstOrNull { shift -> shift.id == it.anchor }
                SketchRect(rect.x + (moved?.dx ?: 0f), rect.y + (moved?.dy ?: 0f), rect.width, rect.height)
            } ?: stoodBox(it, layout)
            hits += ContentHit(ContentTarget(it.id, true), at.x, at.y, at.width, at.height)
            it.card?.drawn?.place(at.x, at.y, prims, controls)
            it.sketch?.let { sketch -> places[sketch.id] = at.x - sketch.left to at.y + (it.card?.drawingAt ?: 0f) }
            // A drag closes the page over the room it had, which is its height and the gap a drop leaves out.
            if (folded != null) box(it.id, it.anchor, at.x, at.y, true, if (it.anchor in inside) max(0f, it.height - 40f) else 0f, it.sketch, it.thread)
            asideLeft = minOf(asideLeft, at.x)
            asideRight = max(asideRight, at.x + at.width)
            bottom = max(bottom, at.y + at.height)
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
            val replies = thread?.messages?.let { rich.thread(it, 0f, words?.height ?: 0f, MARGIN_CARD_WIDTH) }
            val body = RichResult(words?.prims.orEmpty() + replies?.prims.orEmpty(), (words?.height ?: 0f) + (replies?.height ?: 0f), end = replies?.end)
            if (spot != null) {
                // Where the Mac put it: it takes no room in the lanes the phone lays out for the rest.
                prims += body.moved(spot.x, spot.y)
                hits += ContentHit(ContentTarget(id, true), spot.x, spot.y, spot.w, spot.h)
                return
            }
            val card = frames.card(thread ?: Thread(id, null, emptyList(), true), body, MARGIN_CARD_WIDTH, noted?.text ?: summary(thread!!.messages)).drawn
            marginCards[id] = card
            // An answer still arriving has no stored anchor yet: it stands beside the end of its passage.
            val beside = if (id == arriving?.key) thread?.end?.let { MarginAnchor.Text(utf16.at(it).toUInt()) } else null
            marginItems += MarginItem(id, beside ?: noteAnchor(byId[id]), card.height)
        }
        // What Syncr began by itself stands under what it answers, its words with it: the margin is off the phone's screen.
        val own = threads.filter { it.own }.map { it.root }.toSet()
        for (item in items) {
            val body = drawnNote(item, asks)?.takeIf { item.id !in own && item.id !in awayRoots } ?: continue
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

        for ((id, index, above) in inLine) layout.logicalBottoms.getOrNull(index)?.let {
            places[id] = textX to it + above
            val sketch = sketches.firstOrNull { s -> s.id == id }
            if (folded != null && sketch != null && sketch.sketch !in folded) box(sketch.sketch, id, textX + sketch.left, it + above, false, sketch.alone(folded), sketch, null)
        }

        // Free text blocks: the editor sits at the block's origin, its text 45 units lower.
        for (block in note.textBlocks) {
            if (block.role != TextRole.FREE || block.tombstone) continue
            val bx = block.originX + block.transform.tx.toFloat()
            val by = block.originY + block.transform.ty.toFloat()
            val free = freeBlock(block, bx, by, macNote, hide, prims, taskHits)
            hits += free.first
            bottom = max(bottom, max(free.second, placeUnder(free.first, sketches, places, folded)))
        }
        val lines = layout.vlines.mapIndexed { i, v ->
            val next = layout.vlines.getOrNull(i + 1)
            // A line the column wraps ends before the space it broke at; the last line of the text claims only its own height.
            val end = if (next != null && next.logical == v.logical) text.substring(v.start, v.end).trimEnd(' ', '\t').length + v.start else v.end
            TextLine(v.start, end, v.top, next?.top ?: v.used)
        }
        marginRight = max(marginRight, asideRight)
        return NoteTextScene(prims, bottom + 200f, hits, gaps, text, taskHits, itemBoxes(hits), lines,
            places, layout.logicalBottoms.mapIndexed { i, y -> y + (sketchRoom[i] ?: 0f) }, controls, marginRight, asideLeft,
            joined + aside.keys, wait, foldedDrawings(sketches, under, folded), answers,
            document?.takeIf { folded != null }?.let { DropPage(it.id, it.head.operationId, textX, columnWidth, dropLines(text, textX, logical, layout),
                layout.vlines.filter { it.used > 0f }.map { SketchRect(textX, it.top, it.used, 64f) }) },
            placedInk?.shifts?.associate { it.id to (it.dx to it.dy) }.orEmpty(), placedInk?.covered?.mapTo(HashSet()) { it.toInt() }.orEmpty(), feet)
    }

    /**
     * The canvas's text: free blocks wherever they sit, and companion cards beside the box they hang from, placed by the
     * core's shared `layoutCanvasCards` (the Mac runs the same function). No title band, no document column, no margin lanes.
     * A card's anchor is the free block its passage is in, or the canvas box the anchor names; an unknown anchor puts the card
     * at the origin, as the core does. [hide] is a block being edited in the field above the canvas.
     */
    fun buildCanvas(note: NoteSnapshot, hide: String? = null, mac: MacLayout? = null, sketches: List<SketchRoom> = emptyList(),
        folded: Set<String>? = null, live: LiveAsk? = null, rows: Set<String>? = null, syncr: String? = null): NoteTextScene {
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
            bottom = max(bottom, max(textBottom, placeUnder(hit, sketches, places, folded)))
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
        val views = companionThreads(items)
        val asks = views.filter { it.isAsk }.map { it.rootId }.toSet()
        val arriving = live?.takeIf { it.noteId == note.noteId && it.key !in byId }
        val replies = threads(views, arriving, note, byId).associateBy { it.root }
        val frames = Frames(note, byId, folded, rows)
        for (item in items) {
            val body = drawnNote(item, asks) ?: continue
            val words = rich.margin(body.text, body.sources, 0f, 0f, tone)
            val thread = replies[item.id]
            val said = thread?.let { rich.thread(it.messages.drop(if (it.own) 1 else 0), 0f, words.height, MARGIN_CARD_WIDTH) }
            val whole = if (said == null) words else RichResult(words.prims + said.prims, words.height + said.height, end = said.end)
            val card = frames.card(thread ?: Thread(item.id, null, emptyList(), true), whole, MARGIN_CARD_WIDTH, body.text).drawn
            drawn[item.id] = card
            cards += CanvasCard(item.id, body.anchorId, MARGIN_CARD_WIDTH, card.height)
        }
        // A direct ask's thread hangs from its anchor: one card holding the whole conversation.
        val threadCards = HashMap<String, RichResult>()
        for ((root, thread) in replies) {
            if (root in drawn || root == arriving?.key) continue
            val rootBody = byId[root]?.body
            val anchorId = when (rootBody) { is CompanionBody.Anchor -> root; is CompanionBody.MarginNote -> rootBody.anchorId; else -> continue }
            if ((rootBody as? CompanionBody.MarginNote)?.state == MarginState.DISMISSED) continue
            val card = frames.card(thread, rich.thread(thread.messages, 0f, 0f, MARGIN_CARD_WIDTH), MARGIN_CARD_WIDTH, summary(thread.messages)).drawn
            threadCards[root] = card
            cards += CanvasCard(root, anchorId, MARGIN_CARD_WIDTH, card.height)
        }
        val box = arriving?.takeIf { it.reply == null }?.let { boxOf[it.blockId] }
        val thread = arriving?.let { replies[it.key] }
        if (arriving != null && thread != null && box != null) {
            val card = frames.card(thread, rich.thread(thread.messages, 0f, 0f, MARGIN_CARD_WIDTH), MARGIN_CARD_WIDTH, "").drawn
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
        return NoteTextScene(prims, bottom, hits, emptyMap(), "", taskHits, itemBoxes(hits), emptyList(), places, controls = controls,
            foldedDrawings = foldedDrawings(sketches, emptyMap(), folded))
    }

    /** Places the sketches of the free block at [box] under it, one under another; returns where the last one ends. */
    private fun placeUnder(box: ContentHit, sketches: List<SketchRoom>, places: MutableMap<String, Pt>, folded: Set<String>?): Float {
        var y = box.y + box.height
        for (sketch in sketches.sortedBy { it.id }) if (sketch.blockId == box.target.id) {
            places[sketch.id] = box.x to y
            y += sketch.alone(folded)
        }
        return y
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

    /** One answer's card under its passage: [room] is its drawing, which starts [drawingAt] below the card's top. */
    private class Card(val root: String, val messages: List<Pair<MessageWho, String>>, val drawn: RichResult,
        val room: SketchRoom? = null, val drawingAt: Float = 0f,
        /** Where the waiting line stands in it. */
        val waitTop: Float? = null)

    /** A dragged answer: its item and anchor, where it was put, the end of the words it hangs from, and how it looks there. */
    private class Stood(val id: String, val anchor: String, val stand: Standing.Aside, val end: UInt?, val width: Float, val height: Float,
        val card: Card?, val sketch: SketchRoom?, val thread: Thread?)

    /** What every card of a build shares: which have a row, which row, and which are folded. */
    private inner class Frames(private val note: NoteSnapshot, private val byId: Map<String, CompanionItemView>,
        private val folded: Set<String>?, private val rows: Set<String>?) {

        fun card(thread: Thread, body: RichResult, width: Float, summary: String, room: SketchRoom? = null,
            /** A dragged answer: no buttons, and it folds no more. */
            bare: Boolean = false): Card {
            val id = thread.root
            val item = byId[id]
            val actions = when {
                folded == null || bare -> emptyList()
                thread.stopped -> listOf(CardAction.ASK_AGAIN)
                thread.writing -> listOf(CardAction.STOP)
                thread.began != null && note.companionSettings?.settings?.mode == CompanionMode.THINKS_WITH_YOU ->
                    listOf(CardAction.FOLD, CardAction.DISMISS, CardAction.QUIET)
                // A thread hung from a bare anchor has no note to dismiss; neither app makes one.
                item?.body !is CompanionBody.MarginNote -> listOf(CardAction.REPLY, CardAction.FOLD)
                else -> listOf(CardAction.REPLY, CardAction.FOLD, CardAction.DISMISS)
            }
            val away = !bare && !thread.writing && folded?.contains(id) == true
            val under = if (room == null || away) 0f else room.drawing + 2 * JOIN_GAP
            // One Syncr noticed and folded says so until it is opened.
            val line = if (thread.began == Began.NOTICED) "Syncr noticed \u00b7 $summary" else summary
            val why = listOfNotNull(WORDS_GONE.takeIf { thread.gone }, why(thread.began)).joinToString(" \u00b7 ").ifEmpty { null }
            val shown = thread.writing || thread.gone || rows == null || id in rows
            val drawn = rich.framed(id, body, width, line, actions, shown = shown, folded = away, under = under,
                cursor = thread.cursor && !thread.waiting, why = why, drawing = room?.ink.orEmpty())
            // What the row under the drawing takes: more when the line said after it needs one of its own.
            val row = if (actions.isEmpty()) 0f else rich.row(id, actions, 0f, 0f, shown, why = why, width = width).height
            return Card(id, thread.messages, drawn, room.takeUnless { away }, drawn.height - row - under + JOIN_GAP, waitTop = if (thread.waiting) body.height - WaitView.ROOM else null)
        }
    }

    private fun foldedDrawings(sketches: List<SketchRoom>, under: Map<String, SketchRoom>, folded: Set<String>?): Set<String> {
        if (folded == null) return emptySet()
        val withWords = under.values.map { it.sketch }.toSet()
        return under.filterKeys { it in folded }.values.map { it.sketch }.toSet() + sketches.map { it.sketch }.filter { it !in withWords && it in folded }
    }

    /** The one line a folded thread shows: the first answer, and how much more there is. */
    private fun summary(messages: List<Pair<MessageWho, String>>): String {
        val first = (messages.firstOrNull { it.first == MessageWho.COMPANION } ?: messages.firstOrNull())?.second.orEmpty().trim().substringBefore('\n')
        return if (messages.size > 1) "${messages.size - 1} more · $first" else first
    }

    /** The margin note [item] holds, when it is one that is drawn. */
    private fun drawnNote(item: CompanionItemView, asks: Set<String>): CompanionBody.MarginNote? {
        val body = item.body as? CompanionBody.MarginNote ?: return null
        if (body.state == MarginState.DISMISSED) return null
        // An ask's root note is only the thread's header ("Question", read by "You"); its words are the thread.
        if (item.id in asks) return null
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

    private class Thread(val root: String, val end: UInt?, val messages: List<Pair<MessageWho, String>>, val inMargin: Boolean,
        /** Its answer is still arriving: it has only Stop, and a [cursor] until the last letter is here. */
        val writing: Boolean = false, val cursor: Boolean = false,
        /** Why Syncr began it by itself; null: the owner asked. */
        val began: Began? = null,
        /** The note's own words are its first message. */
        val own: Boolean = false, val stopped: Boolean = false, val gone: Boolean = false) {
        /** Nothing of its answer is here yet: the waiting line stands where it will. */
        val waiting get() = writing && !stopped && messages.lastOrNull()?.let { it.first == MessageWho.COMPANION && it.second.isBlank() } == true
    }

    /**
     * The core's threads that have words, in the order their passages end, with the answer still arriving: on the end of the
     * thread it replies to, or as the thread it will be. An ask's own question is not shown: it was asked of the passage.
     */
    private fun threads(views: List<ThreadView>, live: LiveAsk?, note: NoteSnapshot, byId: Map<String, CompanionItemView>): List<Thread> {
        val stored = views.map { view ->
            val root = byId[view.rootId]?.body as? CompanionBody.MarginNote
            val anchor = root?.let { byId[it.anchorId] }?.body as? CompanionBody.Anchor
            val began = anchor?.began
            // With its words deleted it stays one thing, under the paragraph now at that place (the core keeps it).
            val lost = (anchor?.target as? AnchorTarget.Text)?.takeIf { it.detached && note.textBlocks.any { b -> b.id == it.blockId && !b.tombstone } }
            val end = view.anchorEnd ?: lost?.end
            val gone = lost != null
            val said = view.messages.map { m -> m.who to m.text }
            // Begun by Syncr and not asked: the note's own words are the answer.
            val own = began != null && !view.isAsk && end != null
            val shown = when {
                own -> listOf(MessageWho.COMPANION to root!!.text) + said
                view.isAsk && said.firstOrNull()?.first == MessageWho.YOU -> said.drop(1)
                else -> said
            }
            val reply = live?.takeIf { it.reply == view.rootId }
            if (reply?.stopped != null) Thread(view.rootId, end, shown + (MessageWho.YOU to STOPPED), view.inMargin && !own,
                writing = true, began = began, own = own, stopped = true, gone = gone)
            else if (reply == null) Thread(view.rootId, end, shown, view.inMargin && !own, began = began, own = own, gone = gone)
            else Thread(view.rootId, end, shown + listOf(MessageWho.YOU to reply.question, MessageWho.COMPANION to reply.answer.trim()),
                view.inMargin && !own, writing = true, cursor = !reply.done, began = began, own = own, gone = gone)
        }.filter { it.messages.isNotEmpty() }
        val arriving = live?.takeIf { it.reply == null }?.let { liveThread(it, note) }
        return (stored + listOfNotNull(arriving)).sortedBy { it.end ?: UInt.MAX_VALUE }
    }

    private fun liveThread(live: LiveAsk, note: NoteSnapshot): Thread {
        val text = note.textBlocks.firstOrNull { it.id == live.blockId }?.text.orEmpty()
        val start = nearest(text, live.passage, live.start)
        val end = start?.let { text.substring(0, it + live.passage.length).toByteArray().size.toUInt() }
        if (live.stopped != null) return Thread(live.key, end, listOf(MessageWho.YOU to STOPPED), false, writing = true, stopped = true)
        return Thread(live.key, end, listOf(MessageWho.COMPANION to live.answer.trim()),
            live.question == dev.syncr.prototype.companion.PhoneCompanion.CHALLENGE_QUESTION, writing = true, cursor = !live.done)
    }

    /** A dragged answer is as wide as its drawing, and never narrower than 208 pt. */
    private fun asideWidth(sketch: SketchRoom?) = max(624f, sketch?.width ?: 0f)

    /** The lines with words, as a drop reads them: byte offsets, where they lie, and the top of the last visual line. */
    private fun dropLines(text: String, textX: Float, logical: List<MdLine>, layout: DocLayout): List<InkParagraph> = logical.mapIndexedNotNull { i, line ->
        val mine = layout.vlines.filter { it.logical == i }
        if (mine.isEmpty() || mine.all { text.substring(it.start, it.end).isBlank() }) return@mapIndexedNotNull null
        val start = text.substring(0, mine.first().start).toByteArray().size.toUInt()
        val end = text.substring(0, mine.last().end).toByteArray().size.toUInt()
        InkParagraph(start, end, mine.first().top, layout.logicalBottoms[i],
            listOf(InkWord(start, end, SketchRect(textX, mine.last().top, 1f, 44f))))
    }

    /** The thread's words. A waiting one keeps the room of its line instead of the answer not yet here. */
    private fun said(thread: Thread, width: Float): RichResult {
        if (!thread.waiting) return rich.thread(thread.messages, 0f, 0f, width)
        val before = rich.thread(thread.messages.dropLast(1), 0f, 0f, width)
        val height = if (before.height > 0f) before.height + 22f else 0f
        return RichResult(before.prims, height + WaitView.ROOM)
    }

    /** A box round each typed line asked about, for the pen to underline. */
    private fun askedBoxes(live: LiveAsk, text: String, layout: DocLayout, textX: Float): List<SketchRect> {
        val start = nearest(text, live.passage, live.start) ?: return emptyList()
        val end = start + live.passage.length
        val attr = Attr(size = 44f)
        fun along(from: Int, to: Int) = rich.widthOf(text.substring(from, to), listOf(Run(0, to - from, attr)))
        return layout.vlines.filter { it.start < end && it.end > start }.map {
            val a = max(it.start, start)
            val b = minOf(it.end, end).coerceAtLeast(a)
            SketchRect(textX + along(it.start, a), it.top, along(a, b), it.used - it.top)
        }
    }

    companion object {
        /** A free block's text sits this far below its origin (where the editor field opens). */
        const val FREE_TEXT_DROP = 45f
        /** Over and under a drawing that stands between an answer's words and its row. */
        const val JOIN_GAP = 24f
        /** Space between a card and its anchor, and between cards, on the canvas. */
        const val CARD_GAP = 40f
        /** The anchor ID, on the canvas, of an answer still arriving. */
        private const val LIVE_ANCHOR = "live"
        private const val STOPPED = "Stopped"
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

/** Said under an answer whose passage was deleted, in the Mac\'s words. */
internal const val WORDS_GONE = "Its words are gone"

/** The line beside an answer's row that says why nobody had to ask; a noticed one says it in its folded line instead. */
internal fun why(began: Began?): String? = when (began) {
    Began.QUESTION -> "Saw your question"
    Began.SUM -> "Saw your ="
    Began.NOTICED, null -> null
}
