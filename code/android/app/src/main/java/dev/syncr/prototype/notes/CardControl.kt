package dev.syncr.prototype.notes

import dev.syncr.prototype.ui.PenArt
import dev.syncr.prototype.ui.PenArtData
import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.max

/** What a glyph drawn on the page does. */
enum class CardAction { FOLD, PIN, DISMISS, REPLY, MORE, STOP, REPLAY, REMOVE,
    /** The gutter ring beside a paragraph: a plain ring, not a glyph. */
    ASK }

/**
 * A glyph control on the page, centred at ([x], [y]) in canvas units, on the thread, margin card or sketch [id]. [on] is
 * "folded" for [CardAction.FOLD], "pinned" for [CardAction.PIN] and "handwriting" for [CardAction.ASK]. Drawn on the canvas and tapped with a finger only, so
 * the pen writes over it.
 */
data class CardControl(val id: String, val action: CardAction, val x: Float, val y: Float, val on: Boolean = false) {
    val art: PenArt get() = when (action) {
        CardAction.FOLD -> if (on) PenArtData.PAGE_OPEN else PenArtData.PAGE_FOLD
        CardAction.PIN -> PenArtData.PAGE_PIN
        CardAction.DISMISS -> PenArtData.PAGE_CLOSE
        CardAction.REPLY -> PenArtData.PAGE_SEND
        CardAction.MORE -> PenArtData.PAGE_MORE
        CardAction.STOP -> PenArtData.PAGE_STOP
        CardAction.REPLAY -> PenArtData.PAGE_REPLAY
        CardAction.REMOVE -> PenArtData.PAGE_BIN
        CardAction.ASK -> PenArtData.AILASSO
    }

    /** What TalkBack says. */
    val label: String get() = when (action) {
        CardAction.FOLD -> if (on) "Open the thread" else "Fold the thread"
        CardAction.PIN -> if (on) "Unpin: back under its paragraph" else "Pin to the margin"
        CardAction.DISMISS -> "Dismiss"
        CardAction.REPLY -> "Reply"
        CardAction.MORE -> "More actions"
        CardAction.STOP -> "Stop"
        CardAction.REPLAY -> "Replay the sketch"
        CardAction.REMOVE -> "Remove the sketch"
        CardAction.ASK -> if (on) "Ask about this handwriting" else "Ask about this paragraph"
    }

    fun moved(dx: Float, dy: Float) = copy(x = x + dx, y = y + dy)

    companion object {
        /** From one control's centre to the next, and the height of a card's row of them, in canvas units. */
        const val PITCH = 180f
        const val ROW = 104f
        /** A glyph's side as drawn. */
        const val SIZE = 76f

        /**
         * The control a finger at ([x], [y]) means: the nearest one within [reach] (24 dp in canvas units, so a target is
         * 48 dp whatever the zoom) or its own cell, whichever is larger.
         */
        fun hit(controls: List<CardControl>, x: Float, y: Float, reach: Float): CardControl? = controls
            .filter { abs(it.x - x) <= max(reach, PITCH / 2) && abs(it.y - y) <= max(reach, ROW / 2) }
            .minByOrNull { hypot(it.x - x, it.y - y) }
    }
}
