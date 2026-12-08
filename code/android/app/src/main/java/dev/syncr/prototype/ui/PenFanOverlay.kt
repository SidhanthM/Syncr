package dev.syncr.prototype.ui

import androidx.compose.animation.core.Animatable
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.unit.dp
import dev.syncr.prototype.notes.Fan
import dev.syncr.prototype.notes.InkPreferences
import dev.syncr.prototype.notes.InkTool
import dev.syncr.prototype.notes.FanEvent
import dev.syncr.prototype.notes.FanTool
import dev.syncr.prototype.ui.theme.Motion
import dev.syncr.prototype.ui.theme.Syncr

/** The S Pen's fan as the overlay draws it, written from the canvas view's [FanEvent]s. Read only while laying out and drawing. */
@Stable
class PenFanUi {
    var open by mutableStateOf(false)
        private set
    /** Kept after it closes, so the discs fade where they were. */
    var layout by mutableStateOf<Fan.Layout?>(null)
        private set
    /** The disc letting go chooses; -1 is the middle, the default pen. */
    var aim by mutableIntStateOf(-1)
        private set

    fun on(event: FanEvent) {
        when (event) {
            is FanEvent.Opened -> { layout = event.layout; aim = -1; open = true }
            is FanEvent.Aim -> aim = event.index
            is FanEvent.Closed -> open = false
        }
    }
}

/** Choosing [tool] on the fan: as the bar's buttons do (each ink tool with its remembered brush); Type turns on tap-to-type. The pen is the one the bar's pen button gives. */
internal fun ToolState.chosen(tool: FanTool, ink: InkPreferences): ToolState = when (tool) {
    FanTool.PEN -> copy(eraser = false, lasso = false, typing = false, brush = ink.brushFor(InkTool.of(ink.penLook)))
    FanTool.HIGHLIGHTER -> copy(eraser = false, lasso = false, typing = false, brush = ink.brushFor(InkTool.HIGHLIGHTER))
    FanTool.ERASER -> copy(eraser = true, lasso = false, typing = false)
    FanTool.LASSO -> copy(lasso = true, ai = false, eraser = false, typing = false)
    FanTool.AI_LASSO -> copy(lasso = true, ai = true, eraser = false, typing = false)
    FanTool.TYPE -> copy(typing = true, optionsOpen = false)
}.folded()

private fun head(tool: FanTool, pen: Head) = when (tool) {
    FanTool.PEN -> pen
    FanTool.HIGHLIGHTER -> Head.HIGHLIGHTER
    FanTool.ERASER -> Head.ERASER
    FanTool.LASSO -> Head.LASSO
    FanTool.AI_LASSO -> Head.AI_LASSO
    FanTool.TYPE -> Head.CARET
}

private fun label(tool: FanTool) = when (tool) {
    FanTool.PEN -> "Pen"
    FanTool.HIGHLIGHTER -> "Highlighter"
    FanTool.ERASER -> "Eraser"
    FanTool.LASSO -> "Lasso"
    FanTool.AI_LASSO -> "AI Lasso"
    FanTool.TYPE -> "Type"
}

/**
 * The S Pen's fan (brand-handwritten F2): the highlighter, eraser, lasso, AI Lasso and Type on the arc, the pen in the middle, drawn by
 * [FanOverlay]. It opens at once, all discs together; the one the pen aims at swells. It takes no input: the canvas view under it
 * reads the pen. Built for the pen's speed: it stays composed and is hidden at zero alpha (nothing is rebuilt on a press), and the
 * pen's moves and the animation are read only while laying out and drawing.
 */
@Composable
internal fun PenFanOverlay(ui: PenFanUi, penHead: Head) {
    val reduced = Syncr.reducedMotion
    val shown = remember { Animatable(0f) }
    LaunchedEffect(ui.open, reduced) {
        val target = if (ui.open) 1f else 0f
        if (reduced) shown.snapTo(target) else shown.animateTo(target, Motion.fan())
    }
    val items = remember { dev.syncr.prototype.notes.FAN_TOOLS.map { tool -> FanItem(label(tool)) { PenHead(head(tool, Head.FOUNTAIN), size = 24.dp, line = it) } } }
    val centre = remember(penHead) { FanItem(label(FanTool.PEN)) { PenHead(penHead, size = 24.dp, line = it) } }
    // Only the pen reaches it, and it stays composed while hidden: nothing in it is for TalkBack.
    Box(Modifier.fillMaxSize().clearAndSetSemantics { }) { FanOverlay(items, centre, { ui.layout }, { ui.aim }, { shown.value }) }
}
