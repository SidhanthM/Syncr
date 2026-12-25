package dev.syncr.prototype.notes

/**
 * One visual line of the column, canvas units. [end] is the caret spot for end of line: the last character, or on a wrapped
 * line just before the breaking space (after it draws on the next line). [bottom]: end of the line's claim.
 */
internal data class TextLine(val start: Int, val end: Int, val top: Float, val bottom: Float)

/** Where a tap on paper wants the caret. */
internal sealed interface CaretWish {
    /** Exactly this character offset: the end of the line that was tapped beside. */
    data class At(val offset: Int) : CaretWish
    /** On a new empty line after the last one; an empty last line is reused. */
    data object EndOfDocumentNewLine : CaretWish
    data object StartOfDocument : CaretWish
}

/** What a finger tap on the paper does. */
internal sealed interface TapAction {
    /** Inside the palm window after a pen lift: nothing. */
    data object Ignored : TapAction
    /** The tap only dismisses a selection or an open bar or menu (the next tap types). */
    data object Dismiss : TapAction
    /** A rendered task box: flip it, as before. */
    data class Task(val block: String, val line: Int) : TapAction
    /** Companion content opens, and text under the finger types with the caret where it landed, as before. */
    data class Content(val target: ContentTarget) : TapAction
    /** Empty paper types: the caret goes where the wish says. */
    data class Type(val wish: CaretWish) : TapAction
    /** Empty paper with the Lasso tool and a non-empty clipboard: offer Paste at the tap. */
    data object Paste : TapAction
    /** A stroke under the finger, or a tool that does not type (lasso, eraser): the tap goes to the selection as before. */
    data object Selection : TapAction
}

/** What the tap router needs to know about the tap, read when the finger came down and lifted. */
internal data class TapContext(
    /** The finger came down inside the palm window after a pen lift. */
    val palm: Boolean,
    /** A selection existed when the finger came down. */
    val selection: Boolean,
    /** The tool bar, its options or a menu was open when the finger came down (a touch folds them as it lands). */
    val chrome: Boolean,
    val task: Pair<String, Int>?,
    val content: ContentTarget?,
    val onStroke: Boolean,
    /** The Type tool is active, or the tool is one a finger tap may type with (not Lasso or Eraser). */
    val typingAllowed: Boolean,
    val lines: List<TextLine>,
    /** The pen is out of its holster: a finger tap doesn't start typing unless the Type tool is active. */
    val penOut: Boolean = false,
    /** The Type tool is active, however it was entered. */
    val typingTool: Boolean = false,
    /** The Lasso tool is the active tool. */
    val lassoTool: Boolean = false,
    /** Syncr's clipboard holds something. */
    val clipboard: Boolean = false,
)

/** The single place deciding what a finger tap on paper does. Pure. Double-tap wait and keyboard are the canvas's job. */
internal object TapRouter {
    fun route(y: Float, c: TapContext): TapAction {
        if (c.palm) return TapAction.Ignored
        c.task?.let { return TapAction.Task(it.first, it.second) }
        val content = c.content
        // Companion content opens as before, even over a selection or an open bar.
        if (content != null && content.response) return TapAction.Content(content)
        if (c.selection || c.chrome) return TapAction.Dismiss
        if (c.onStroke) return TapAction.Selection
        if (c.lassoTool && c.clipboard && content == null) return TapAction.Paste
        if (!c.typingAllowed || (c.penOut && !c.typingTool)) return TapAction.Selection
        if (content != null) return TapAction.Content(content)
        return TapAction.Type(wish(y, c.lines))
    }

    /** Beside a line: its end. Below the last line: a new last line. Above the first: the start. */
    fun wish(y: Float, lines: List<TextLine>): CaretWish {
        if (lines.isEmpty()) return CaretWish.StartOfDocument
        if (y < lines.first().top) return CaretWish.StartOfDocument
        if (y >= lines.last().bottom) return CaretWish.EndOfDocumentNewLine
        // A gap between lines belongs to the line above it.
        val line = lines.lastOrNull { it.top <= y } ?: lines.first()
        return CaretWish.At(line.end)
    }

    /**
     * Text and caret a [wish] starts typing with. A new line is added only if the last has words; the flag says the newline is
     * the tap's, not the writer's.
     */
    fun place(wish: CaretWish, text: String): Triple<String, Int, Boolean> = when (wish) {
        is CaretWish.At -> Triple(text, wish.offset.coerceIn(0, text.length), false)
        CaretWish.StartOfDocument -> Triple(text, 0, false)
        CaretWish.EndOfDocumentNewLine ->
            if (text.isEmpty() || text.endsWith("\n")) Triple(text, text.length, false) else Triple(text + "\n", text.length + 1, true)
    }
}

/**
 * Whether a lifted tap must wait for a second: only with double-tap fit on and Type inactive; the wait is the system
 * double-tap timeout, never longer.
 */
internal fun typingWaitMs(doubleTapFit: Boolean, typingTool: Boolean, systemDoubleTapMs: Long): Long =
    if (doubleTapFit && !typingTool) systemDoubleTapMs else 0L
