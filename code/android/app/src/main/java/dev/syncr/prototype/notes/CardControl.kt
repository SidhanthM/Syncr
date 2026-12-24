package dev.syncr.prototype.notes

import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.max

/** What a control on the page does. */
enum class CardAction { REPLY, FOLD, DISMISS,
    /** "Only when I ask": the note stops answering by itself. */
    QUIET, STOP,
    /** Under "Stopped": the same question again. */
    ASK_AGAIN,
    /** The note's title, drawn on the page. */
    RENAME,
    /** The loop of a dragged answer's handle; drawn and held by the view's own drag layer. */
    MOVE,
    /** The gutter ring beside a paragraph: a plain ring, not a button. */
    ASK }

/**
 * A control on the page, centred at ([x], [y]) and [w] by [h] as drawn, in canvas units, on the answer or drawing [id]. [on]
 * is "folded" for [CardAction.FOLD] and "handwriting" for [CardAction.ASK]; [said] is added to what TalkBack says. Drawn on
 * the canvas and tapped with a finger only, so the pen writes over it.
 */
data class CardControl(val id: String, val action: CardAction, val x: Float, val y: Float, val on: Boolean = false,
    val w: Float = BUTTON, val h: Float = BUTTON, val said: String = "",
    /** A place to touch only: not a button of its own for TalkBack. */
    val quiet: Boolean = false) {

    /** What TalkBack says. */
    val label: String get() = when (action) {
        CardAction.REPLY -> "Reply"
        CardAction.FOLD -> if (on) "Open the answer" else "Fold the answer"
        CardAction.DISMISS -> "Remove the answer"
        CardAction.QUIET -> "Only when I ask"
        CardAction.STOP -> "Stop"
        CardAction.ASK_AGAIN -> "Ask again"
        CardAction.RENAME -> "Rename the note"
        CardAction.MOVE -> "Move answer"
        CardAction.ASK -> if (on) "Ask about this handwriting" else "Ask about this paragraph"
    } + if (said.isEmpty()) "" else ". $said"

    fun moved(dx: Float, dy: Float) = copy(x = x + dx, y = y + dy)

    /** How far a point is from the box as drawn: 0 inside it. */
    fun away(px: Float, py: Float) = hypot(max(0f, abs(px - x) - w / 2), max(0f, abs(py - y) - h / 2))

    companion object {
        /** A button's drawn height, and the room a row of them takes under an answer, in canvas units. */
        const val BUTTON = 104f
        const val ROW = 132f

        /**
         * The control a finger at ([x], [y]) means: of those within [reach] (24 dp in canvas units, so a target is 48 dp
         * whatever the zoom) or their own box, the one whose box is nearest, so x never reaches over Fold.
         */
        fun hit(controls: List<CardControl>, x: Float, y: Float, reach: Float): CardControl? = controls
            .filter { abs(it.x - x) <= max(reach, it.w / 2) && abs(it.y - y) <= max(reach, it.h / 2) }
            .minWithOrNull(compareBy({ it.away(x, y) }, { hypot(it.x - x, it.y - y) }))
    }
}
