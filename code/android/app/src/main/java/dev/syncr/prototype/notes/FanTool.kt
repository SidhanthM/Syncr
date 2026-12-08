package dev.syncr.prototype.notes

/** The tools on the S Pen's fan: the pen (the default) in the middle, the others round it. */
enum class FanTool { PEN, HIGHLIGHTER, ERASER, LASSO, AI_LASSO, TYPE }

/** The tools on the arc, in the fan's order; the disc at index i of the [Fan] is the tool at index i, and no disc (-1) is the pen. */
val FAN_TOOLS = listOf(FanTool.HIGHLIGHTER, FanTool.ERASER, FanTool.LASSO, FanTool.AI_LASSO, FanTool.TYPE)

/** The tool letting go would choose when the fan aims at disc [index]. */
fun fanTool(index: Int): FanTool = FAN_TOOLS.getOrElse(index) { FanTool.PEN }

/** What the fan tells whoever draws it. Positions are the canvas view's pixels. */
sealed interface FanEvent {
    /** The fan opened round the pen. */
    data class Opened(val layout: Fan.Layout) : FanEvent
    /** The disc letting go now would choose changed (-1: the middle, the default pen). */
    data class Aim(val index: Int) : FanEvent
    /** The fan closed; [chosen] is the tool picked, or null when it was dismissed. */
    data class Closed(val chosen: FanTool?) : FanEvent
}
