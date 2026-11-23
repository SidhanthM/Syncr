package dev.syncr.prototype.tablet

import dev.syncr.core.BrushSize
import dev.syncr.prototype.notes.InkCodec
import dev.syncr.prototype.notes.InkPreferences
import dev.syncr.prototype.notes.InkTool
import dev.syncr.core.PadToolMessage
import dev.syncr.core.PenLook
import dev.syncr.prototype.ui.ToolState

/**
 * The tool state as the link carries it (tablet-tools-v1 W.1), and back. Pure: the preferences and the tool choice go in, the
 * message (with `n` left at 0; the session numbers what it sends) or the new preferences and tool choice come out.
 */
object PadTools {
    private val tools = InkTool.entries

    private fun InkTool.key() = name.lowercase()

    /** The tool state of [prefs] and [tools] as a `tool` message. */
    fun toWire(prefs: InkPreferences, tools: ToolState): PadToolMessage = PadToolMessage(
        tool = when {
            tools.typing -> "typing"
            tools.lasso -> "lasso"
            tools.eraser -> "eraser"
            tools.highlighter -> "highlighter"
            else -> "pen"
        },
        pen = prefs.penLook.name.lowercase(),
        sizes = this.tools.associate { it.key() to prefs.sizeFor(it).name.lowercase() },
        inks = this.tools.associate { it.key() to InkCodec.encode(prefs.inkFor(it)) },
        lassoBox = prefs.lassoBox,
        n = 0,
    )

    /** What a received `tool` makes of the preferences and the tool choice (the bar's open state is kept). */
    fun fromWire(wire: PadToolMessage, prefs: InkPreferences, current: ToolState): Pair<InkPreferences, ToolState> {
        var next = prefs.copy(
            penLook = PenLook.entries.firstOrNull { it.name.lowercase() == wire.pen } ?: prefs.penLook,
            lassoBox = wire.lassoBox,
        )
        for (tool in tools) {
            wire.sizes[tool.key()]?.let { text -> BrushSize.entries.firstOrNull { it.name.lowercase() == text }?.let { next = next.withSize(tool, it) } }
            val ink = InkCodec.decodeInk(wire.inks[tool.key()])
            if (ink != null && ink != next.inkFor(tool)) next = next.withInk(tool, ink)
        }
        val pen = InkTool.of(next.penLook)
        val tools = when (wire.tool) {
            "highlighter" -> current.copy(eraser = false, lasso = false, typing = false, brush = next.brushFor(InkTool.HIGHLIGHTER))
            "eraser" -> current.copy(eraser = true, lasso = false, typing = false)
            "lasso" -> current.copy(eraser = false, lasso = true, typing = false)
            "typing" -> current.copy(eraser = false, lasso = false, typing = true)
            else -> current.copy(eraser = false, lasso = false, typing = false, brush = next.brushFor(pen))
        }
        // A pen or highlighter whose ink or size changed on the other side keeps the tool it is and takes the new brush.
        val wasHighlighter = current.brush.family == dev.syncr.core.BrushFamily.HIGHLIGHTER
        val brushed = if (tools.eraser || tools.lasso || tools.typing) tools.copy(brush = next.brushFor(if (wasHighlighter) InkTool.HIGHLIGHTER else pen)) else tools
        return next to brushed
    }
}
