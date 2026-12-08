package dev.syncr.prototype.tablet

import dev.syncr.core.PadTool
import dev.syncr.core.PadToolMessage
import dev.syncr.prototype.notes.InkCodec
import dev.syncr.prototype.notes.InkPreferences
import dev.syncr.prototype.notes.InkTool
import dev.syncr.core.InkTool as WireInkTool
import dev.syncr.prototype.ui.ToolState

/**
 * The tool state as the link carries it (tablet-tools-v1 W.1), and back. Pure: the preferences and the tool choice go in, the
 * message (with `n` left at 0; the session numbers what it sends) or the new preferences and tool choice come out.
 */
object PadTools {
    private val tools = InkTool.entries

    /** The app's drawing tool as the link names it: the one place the two enums meet. */
    private fun InkTool.wire() = when (this) {
        InkTool.FOUNTAIN -> WireInkTool.FOUNTAIN
        InkTool.BALLPOINT -> WireInkTool.BALLPOINT
        InkTool.FINELINER -> WireInkTool.FINELINER
        InkTool.HIGHLIGHTER -> WireInkTool.HIGHLIGHTER
    }

    /** The tool state of [prefs] and [tools] as a `tool` message. */
    fun toWire(prefs: InkPreferences, tools: ToolState): PadToolMessage = PadToolMessage(
        tool = when {
            tools.typing -> PadTool.TYPING
            tools.lasso -> PadTool.LASSO
            tools.eraser -> PadTool.ERASER
            tools.highlighter -> PadTool.HIGHLIGHTER
            else -> PadTool.PEN
        },
        pen = prefs.penLook,
        sizes = this.tools.associate { it.wire() to prefs.sizeFor(it) },
        inks = this.tools.associate { it.wire() to InkCodec.encode(prefs.inkFor(it)) },
        lassoBox = prefs.lassoBox,
        n = 0,
    )

    /** What a received `tool` makes of the preferences and the tool choice (the bar's open state is kept). */
    fun fromWire(wire: PadToolMessage, prefs: InkPreferences, current: ToolState): Pair<InkPreferences, ToolState> {
        var next = prefs.copy(
            penLook = wire.pen,
            lassoBox = wire.lassoBox,
        )
        for (tool in tools) {
            wire.sizes[tool.wire()]?.let { next = next.withSize(tool, it) }
            val ink = InkCodec.decodeInk(wire.inks[tool.wire()])
            if (ink != null && ink != next.inkFor(tool)) next = next.withInk(tool, ink)
        }
        val pen = InkTool.of(next.penLook)
        val tools = when (wire.tool) {
            PadTool.HIGHLIGHTER -> current.copy(eraser = false, lasso = false, typing = false, brush = next.brushFor(InkTool.HIGHLIGHTER))
            PadTool.ERASER -> current.copy(eraser = true, lasso = false, typing = false)
            PadTool.LASSO -> current.copy(eraser = false, lasso = true, ai = false, typing = false) // the pad has no AI Lasso
            PadTool.TYPING -> current.copy(eraser = false, lasso = false, typing = true)
            PadTool.PEN -> current.copy(eraser = false, lasso = false, typing = false, brush = next.brushFor(pen))
        }
        // A pen or highlighter whose ink or size changed on the other side keeps the tool it is and takes the new brush.
        val wasHighlighter = current.brush.family == dev.syncr.core.BrushFamily.HIGHLIGHTER
        val brushed = if (tools.eraser || tools.lasso || tools.typing) tools.copy(brush = next.brushFor(if (wasHighlighter) InkTool.HIGHLIGHTER else pen)) else tools
        return next to brushed
    }
}
