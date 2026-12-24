package dev.syncr.prototype.notes

import android.graphics.RectF
import android.view.ViewConfiguration
import dev.syncr.core.TextRole
import dev.syncr.prototype.editor.EditorExtras
import dev.syncr.prototype.editor.TextSel

/**
 * [NoteCanvasView]'s side of typing on the page: opens the field ([CanvasTextInput]) over the block being typed, zooming until
 * it is legible; decides where a tap on empty paper puts the caret or a new free block; and waits out a double tap before it opens.
 */
internal class CanvasTyping(private val view: NoteCanvasView) {
    val input = CanvasTextInput(view)
    private var lastTap: Pair<Float, Float>? = null
    /** Where a tap on empty paper (or the Type tool) wants the caret; read once when the field opens. */
    private var caretWish: CaretWish? = null
    /** The field opened on a newline the tap added itself: nothing is stored unless something is typed. */
    var startedOnNewLine = false
        private set
    /** Where the caret was when typing last ended, for the Type tool to return to. */
    private var lastCaret: Int? = null
    var editingBlock: String? = null
        private set
    /** The canvas units the open field needs the page to reach; 0 with none. */
    var editorBottom = 0f
        private set
    /** A new free text block the next editor opens on (set by a tap on a page other than the one the document lives on). */
    private var freePlace: FreePlace? = null
    private var pendingWish: CaretWish? = null
    /** This touch's double tap already zoomed, so its taps open no field. */
    private var fitTookTap = false
    private val startPending = Runnable { openPending() }

    /**
     * Starts typing in block [draft] (the note's document when it has no ID). Like Obsidian's reading view, the page is
     * zoomed so the text column fills the screen when the text would otherwise be under 15 sp; the zoom stays. The caret goes where the
     * tap says, else to [caret], where it was before the phone was turned.
     */
    fun begin(draft: TextDraft, value: String, caret: Int?, state: (TextSel, Boolean, Boolean) -> Unit) {
        // A selection that comes, moves or goes moves the Ask pill with it; a bare caret redraws nothing.
        var selecting = false
        var paragraph = -1
        input.onState = { next, undo, redo ->
            state(next, undo, redo)
            // The gutter ring follows the caret from paragraph to paragraph.
            val at = next.text.lastIndexOf('\n', next.end - 1)
            if (selecting || !next.caret || at != paragraph) view.invalidate()
            selecting = !next.caret
            paragraph = at
        }
        input.onPan = { dx, dy -> view.viewport.navigate(dx, dy, 1f, 0f, 0f); view.invalidate() }
        input.onFling = { vy -> view.fling(0f, vy) }
        input.onExtent = { bottom -> editorBottom = if (bottom > 0f) bottom + 900f else 0f; view.refreshGeometry() }
        val snapshot = view.textSnapshot
        val block = snapshot?.textBlocks?.firstOrNull { it.id == draft.blockId }
        val document = block == null || block.role == TextRole.DOCUMENT
        val place = draft.place?.takeIf { draft.blockId == null }
        val rect = draft.blockId?.let(view.text::bounds) ?: if (place != null) {
            // A new free block: its field sits where the tap was, the text 45 units below the block's origin as drawn.
            RectF(place.x, place.y + 45f, place.x + place.width, place.y + 45f + 64f)
        } else if (document) {
            RectF(100f, 260f, (block?.width ?: 1600f) - 100f, 324f)
        } else {
            RectF(block!!.originX + block.transform.tx.toFloat(), block.originY + block.transform.ty.toFloat(),
                block.originX + block.transform.tx.toFloat() + block.width, block.originY + block.transform.ty.toFloat() + 64f)
        }
        editingBlock = draft.blockId ?: place?.blockId ?: snapshot?.textBlocks?.firstOrNull { it.role == TextRole.DOCUMENT && !it.tombstone }?.id
        // Where the tap landed on the page, kept in canvas units so a zoom changes nothing about it.
        val sheetTap = lastTap?.let { view.textMapping()?.toSheet(it.first, it.second) } ?: (rect.left to rect.top)
        legibleZoom(rect, sheetTap)
        val extras = view.text.extras()?.takeIf { it.second == value }
        val placed = caretWish?.let { TapRouter.place(it, value) }
        startedOnNewLine = placed?.third == true
        input.begin(placed?.first ?: value, rect, sheetTap, EditorExtras(extras?.first.orEmpty(), if (extras == null) emptySet() else view.text.inkCovered()), view.contentDark, placed?.second ?: caret?.coerceAtMost(value.length))
        lastTap = null; caretWish = null
        view.showText(editingBlock)
    }

    /** Zooms so the text column fills the width with a 16 dp gutter when body text would be under 15 sp (§5.3). */
    private fun legibleZoom(rect: RectF, anchor: Pair<Float, Float>) {
        val m = view.viewport.mapping ?: return
        val tm = view.textMapping() ?: return
        val density = view.resources.displayMetrics.density
        if (MacMetrics.BODY * m.scale / density >= LEGIBLE_SP) return
        val target = (view.width - 2f * GUTTER_DP * density) / rect.width()
        if (target <= m.scale * 1.02f) return // the fit shows the column already: no jump for a hair's breadth
        view.viewport.fitText(target, GUTTER_DP * density - rect.left * target, anchor.second, tm.toScreen(anchor.first, anchor.second).second)
        view.invalidate()
    }

    fun end() {
        if (input.active) lastCaret = input.current().end
        input.end(); editingBlock = null; editorBottom = 0f
        view.showText(null)
        view.refreshGeometry()
    }

    fun takeFreePlace(): FreePlace? = freePlace.also { freePlace = null }

    /** The words selected in the open field, as a passage, and the box round them in canvas units. */
    fun selection(): Pair<Passage, RectF>? {
        val box = input.selectionBounds() ?: return null
        val now = input.current()
        if (now.text.substring(now.lo, now.hi).isBlank()) return null
        val span = dev.syncr.prototype.companion.PhoneCompanion.passage(now.text, now.lo, now.hi) ?: return null
        return Passage(editingBlock, span.start, now.text.substring(span.start, span.end)) to box
    }

    /** The paragraph holding the caret, and the box round it in canvas units. */
    fun caretParagraph(): Pair<Passage, RectF>? {
        if (!input.active) return null
        val now = input.current()
        val passage = paragraphAt(editingBlock, now.text, now.end) ?: return null
        val box = input.boundsOf(passage.start, passage.start + passage.text.length) ?: return null
        // The ring stands beside the column, wherever on its line the paragraph begins.
        input.bounds?.let { box.left = it.left; box.right = it.right }
        return passage to box
    }

    /** The Type tool: typing starts where the caret was last, or on a new line at the end of the document. */
    fun start() {
        if (view.props.reading) return
        if (view.canvasMode != null) {
            val m = view.viewport.mapping ?: return
            val (cx, cy) = m.toSheet(view.width * 0.1f, view.height * 0.3f)
            newFreeText(cx, cy)
            return
        }
        caretWish = lastCaret?.let { CaretWish.At(it) } ?: CaretWish.EndOfDocumentNewLine
        open()
    }

    /** A tap at screen ([x], [y]) on written content: the field that opens remembers where it was. */
    fun tappedContent(x: Float, y: Float) { lastTap = x to y }

    /**
     * A tap on empty paper, at screen ([sx], [sy]) and canvas ([cx], [cy]): on a canvas a new free text at once; on a note the
     * field opens with the caret where [wish] says, after the double-tap wait where there is one.
     */
    fun tappedEmpty(sx: Float, sy: Float, cx: Float, cy: Float, wish: CaretWish) {
        lastTap = sx to sy
        if (view.canvasMode != null) { newFreeText(cx, cy); return }
        if (fitTookTap) return
        val wait = typingWaitMs(view.props.doubleTapFit, view.props.typing, ViewConfiguration.getDoubleTapTimeout().toLong())
        pendingWish = wish
        if (wait == 0L) openPending() else view.postDelayed(startPending, wait)
    }

    /** A finger or pen went down: a second touch within the double-tap window cancels typing. */
    fun newTouch() { fitTookTap = false; cancelPending() }

    /** The double tap zoomed: it was no wish to type. */
    fun doubleTapFitted() { fitTookTap = true; cancelPending() }

    fun detached() { view.removeCallbacks(startPending) }

    private fun cancelPending() { view.removeCallbacks(startPending); pendingWish = null }

    /** The tap's wait is over (or there was none): open the field with the caret where the wish says. */
    private fun openPending() {
        val wish = pendingWish ?: return
        pendingWish = null
        if (input.active) return
        caretWish = wish
        open()
    }

    private fun open() = view.callbacks.onContent(ContentTarget("", false))

    /** A new free text block whose editor opens at ([x], [y]) in canvas units. */
    private fun newFreeText(x: Float, y: Float) {
        if (input.active) return
        val scale = view.viewport.mapping?.scale ?: return
        // As wide as 80% of the screen at this zoom, within what a text card is comfortable at.
        val width = (view.width * 0.8f / scale).coerceIn(FREE_MIN_WIDTH, FREE_MAX_WIDTH)
        val sheet = view.textSnapshot?.sheets?.firstOrNull() ?: return
        // The block is made with its first words, in the one sheet of a canvas, under the ID chosen here.
        freePlace = FreePlace(sheet.id, x, y - NoteTextSceneBuilder.FREE_TEXT_DROP, width, ReadyIds.next())
        caretWish = null
        open()
    }

    private companion object {
        /** A new free text block's width in canvas units, at the narrowest and the widest. */
        const val FREE_MIN_WIDTH = 400f
        const val FREE_MAX_WIDTH = 1200f
        const val LEGIBLE_SP = 15f
        const val GUTTER_DP = 16f
    }
}
