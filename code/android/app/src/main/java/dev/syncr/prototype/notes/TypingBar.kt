package dev.syncr.prototype.notes

/** What the bar of typing options does around the keyboard (flow-v1 I.3). Pure. */
object TypingBar {
    /** Shown only while a field is being edited and the soft keyboard is up (or a hardware keyboard is attached). */
    fun visible(editing: Boolean, imeVisible: Boolean, hardwareKeyboard: Boolean) = editing && (imeVisible || hardwareKeyboard)

    /** How far up its resting place the bar is: the keyboard's own height as a share of the tallest it has been. 1 with a hardware keyboard. */
    fun lift(imeBottom: Int, imeMax: Int, hardwareKeyboard: Boolean): Float =
        if (hardwareKeyboard || imeMax <= 0) (if (hardwareKeyboard) 1f else 0f) else (imeBottom.toFloat() / imeMax).coerceIn(0f, 1f)

    /**
     * The tool bubble shows whenever the typing bar does not: with no editing session, and also while a session is alive with the
     * keyboard down (the bar has left with it). It goes again when the keyboard and bar come back.
     */
    fun bubbleVisible(editing: Boolean, barShown: Boolean) = !editing || !barShown

    /** The keyboard has just gone away while editing: what was typed is stored now. */
    fun flushOnHide(wasVisible: Boolean, nowVisible: Boolean, editing: Boolean) = editing && wasVisible && !nowVisible
}

/** One press of Back, top rung first (flow-v1 I.4). */
enum class BackStep { CLOSE_MENU, CLOSE_STYLE, DESELECT, FOLD_TOOLS, HIDE_KEYBOARD, END_EDITING, LEAVE }

/** What is open, read when Back is pressed. */
data class BackState(
    val menu: Boolean = false, val style: Boolean = false, val selection: Boolean = false, val tools: Boolean = false,
    val keyboard: Boolean = false, val editing: Boolean = false,
)

object BackLadder {
    /**
     * Slash or wiki menu, the selection's Style panel, the selection, an open tool bar or its options, the keyboard, the
     * editing session (ends, flushed), then the document.
     */
    fun next(s: BackState): BackStep = when {
        s.menu -> BackStep.CLOSE_MENU
        s.style -> BackStep.CLOSE_STYLE
        s.selection -> BackStep.DESELECT
        s.tools -> BackStep.FOLD_TOOLS
        s.keyboard -> BackStep.HIDE_KEYBOARD
        s.editing -> BackStep.END_EDITING
        else -> BackStep.LEAVE
    }
}
