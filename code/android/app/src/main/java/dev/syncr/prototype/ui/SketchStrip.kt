package dev.syncr.prototype.ui

import android.graphics.PointF
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.paneTitle
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import dev.syncr.core.SketchEvent
import dev.syncr.core.SketchWaitInput
import dev.syncr.core.SketchWaitView
import dev.syncr.core.sketchWaitView
import dev.syncr.prototype.companion.PhoneCompanion
import dev.syncr.prototype.notes.PlayingSketch
import dev.syncr.prototype.ui.theme.Radius
import dev.syncr.prototype.ui.theme.Space
import dev.syncr.prototype.ui.theme.Syncr
import dev.syncr.prototype.ui.theme.floatingSurface

/** Shared core projection so phone and Mac never drift on strip copy or button visibility. */
internal fun sketchStripView(sketch: PlayingSketch): SketchWaitView = sketchWaitView(
    SketchWaitInput(
        brief = null,
        label = sketch.header?.label,
        hedging = false,
        restarting = false,
        handwriting = sketch.underline <= 0f,
        inWords = sketch.refused,
        held = sketch.held,
        queued = false,
        stoppable = !sketch.storing,
    ),
)

/** The strip's one line: only what is true of [sketch] now. */
internal fun sketchStripLine(sketch: PlayingSketch): String = sketchStripView(sketch).message

/**
 * The plan of a sketch being drawn, at [at] (screen pixels in the canvas's frame, kept on screen): what it is and what is in
 * it as the item says so, with Stop and Change…. Change… holds the drawing while its one line is typed.
 */
@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun SketchStrip(sketch: PlayingSketch, at: PointF, onStop: () -> Unit, onHold: (Boolean) -> Unit, onRedirect: (String) -> Unit) {
    val c = Syncr.colors
    var screen by remember { mutableStateOf(IntSize.Zero) }
    var size by remember { mutableStateOf(IntSize.Zero) }
    var words by remember { mutableStateOf("") }
    // What had arrived when the field opened; what arrives after shows when it closes.
    var frozen by remember { mutableStateOf<SketchEvent.Header?>(null) }
    fun close() { words = ""; onHold(false) }
    fun submit() { if (words.isBlank()) close() else onRedirect(words.trim()) }
    BackHandler(enabled = sketch.held) { close() }
    Box(Modifier.fillMaxSize().imePadding().onSizeChanged { screen = it }) {
        Column(Modifier.offset {
            IntOffset(at.x.toInt().coerceIn(0, maxOf(0, screen.width - size.width)),
                (at.y.toInt() + 8.dp.roundToPx()).coerceIn(0, maxOf(0, screen.height - size.height)))
        }.onSizeChanged { size = it }.widthIn(max = 340.dp).floatingSurface(Radius.m).padding(horizontal = Space.m, vertical = Space.xs)
            .semantics { paneTitle = "Sketch plan" }, verticalArrangement = Arrangement.spacedBy(Space.xs)) {
            val view = sketchStripView(sketch)
            Text(view.message, style = Syncr.type.caption, color = c.ink,
                modifier = Modifier.padding(top = Space.xs).semantics { liveRegion = LiveRegionMode.Polite })
            val parts = (if (sketch.held) frozen else sketch.header)?.parts.orEmpty()
            if (parts.isNotEmpty()) FlowRow(horizontalArrangement = Arrangement.spacedBy(Space.xs), verticalArrangement = Arrangement.spacedBy(Space.xs)) {
                parts.forEach { Text(it, style = Syncr.type.caption, color = c.muted,
                    modifier = Modifier.border(1.dp, c.dots, Radius.s).padding(horizontal = Space.s)) }
            }
            if (sketch.held) {
                val focus = remember { FocusRequester() }
                LaunchedEffect(Unit) { focus.requestFocus() }
                SyncrTextField(words, { if (it.length <= PhoneCompanion.MAX_QUESTION) words = it }, Modifier.focusRequester(focus),
                    placeholder = "e.g. make it a side-by-side table", singleLine = true,
                    keyboardOptions = KeyboardOptions(imeAction = ImeAction.Send), keyboardActions = KeyboardActions(onSend = { submit() }))
            }
            if (view.canStop || view.canChange) Row {
                if (view.canStop) TextAction("Stop", onStop, tone = ActionTone.DESTRUCTIVE)
                if (sketch.held && view.canStop) TextAction(if (words.isBlank()) "Close" else "Redirect", { submit() })
                else if (view.canChange) TextAction("Change…", { frozen = sketch.header; onHold(true) })
            }
        }
    }
}
