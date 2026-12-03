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
    private var pendingFreeTap: FreePlace? = null
    private var pendingWish: CaretWish? = null
    /** This touch's double tap already zoomed, so its taps open no field. */
    private var fitTookTap = false
    private val startPending = Runnable { openPending() }

    /**
     * Starts typing in block [draft] (the note's document when it has no ID). Like Obsidian's reading view, the page is
     * zoomed so the text column fills the screen when the text would otherwise be under 15 sp; the zoom stays.
     */
    fun begin(draft: TextDraft, value: String, state: (TextSel, Boolean, Boolean) -> Unit) {
        input.onState = state
        input.onPan = { dy -> view.viewport.navigate(0f, dy, 1f, 0f, 0f); view.invalidate() }
        input.onFling = { vy -> view.fling(0f, vy) }
        input.onExtent = { bottom -> editorBottom = if (bottom > 0f) bottom + 900f else 0f; view.refreshGeometry() }
        val snapshot = view.textSnapshot
        val block = snapshot?.textBlocks?.firstOrNull { it.id == draft.blockId }
        val document = block == null || block.role == TextRole.DOCUMENT
        val place = draft.place?.takeIf { draft.blockId == null }
        val rect = draft.blockId?.let(view.text::bounds) ?: if (place != null) {
            // A new free block: its field sits where the tap was, the text 45 units below the block's origin as drawn.
            val (dx, dy) = view.textOffsets[place.sheetId] ?: (0f to 0f)
            RectF(place.x + dx, place.y + dy + 45f, place.x + dx + place.width, place.y + dy + 45f + 64f)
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
        val extras = view.text.extras()?.takeIf { it.third == value }
        val placed = caretWish?.let { TapRouter.place(it, value) }
        startedOnNewLine = placed?.third == true
        input.begin(placed?.first ?: value, rect, sheetTap, EditorExtras(extras?.first.orEmpty(), extras?.second.orEmpty()), view.contentDark, placed?.second)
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
        if (target <= m.scale) return
        view.viewport.fitText(target, GUTTER_DP * density - (rect.left + view.textOffset.first) * target, anchor.second + view.textOffset.second, tm.toScreen(anchor.first, anchor.second).second)
        view.invalidate()
    }

    fun end() {
        if (input.active) lastCaret = input.current().end
        input.end(); editingBlock = null; editorBottom = 0f
        view.showText(null)
        view.refreshGeometry()
    }

    fun takeFreePlace(): FreePlace? = freePlace.also { freePlace = null }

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
        pendingFreeTap = freePlaceAt(sx, sy)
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
        freePlace = pendingFreeTap; pendingFreeTap = null
        caretWish = if (freePlace != null) null else wish
        open()
    }

    private fun open() = view.callbacks.onContent(ContentTarget("", false))

    /** Where a tap on empty paper makes a free block: on a page that does not hold the document, at the tap. */
    private fun freePlaceAt(x: Float, y: Float): FreePlace? {
        val snapshot = view.textSnapshot ?: return null
        val (cx, cy) = view.viewport.mapping?.toSheet(x, y) ?: return null
        val page = view.pages.pageAt(cx, cy) ?: return null
        if (page.sheetId == PageNav.textSheet(snapshot, view.pages.spots)) return null
        val ox = (cx - page.x).coerceIn(40f, maxOf(40f, page.width - 340f))
        val oy = (cy - page.y - 45f).coerceIn(0f, maxOf(0f, page.height - 140f))
        return FreePlace(page.sheetId, ox, oy, minOf(900f, page.width - ox - 40f).coerceAtLeast(300f), ReadyIds.next())
    }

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
