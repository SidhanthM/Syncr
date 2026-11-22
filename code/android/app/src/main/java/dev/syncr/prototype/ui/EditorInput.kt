package dev.syncr.prototype.ui

import androidx.activity.compose.BackHandler
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.platform.LocalContext
import dev.syncr.prototype.notes.BackLadder
import dev.syncr.prototype.notes.BackState
import dev.syncr.prototype.notes.BackStep
import dev.syncr.prototype.notes.NoteCanvasView
import dev.syncr.prototype.notes.PenButtons

/** What a double press of the pen's button does to the tool: Typing on, or off again, back to the tool before (flow-v1 I.2). */
internal fun ToolState.doublePressed() = if (typing) copy(typing = false) else copy(typing = true, optionsOpen = false).folded()

/**
 * The editor's pen and Back rules, composed for the whole editor whether a text field is open or not (flow-v1 I.1 to I.4):
 * the holster listener, the double press of the S Pen's button, and the Back ladder's rungs above the keyboard.
 */
@Composable
internal fun EditorInput(tools: ToolState, actions: NoteActions, view: NoteCanvasView?, reading: Boolean, selection: Boolean,
    style: Boolean = false, onCloseStyle: () -> Unit = {}, onEndEditing: () -> Unit) {
    val context = LocalContext.current
    val prefs by remember(context) { AppPreferencesStore.state(context) }.collectAsState()
    PenHolsterEffect { inserted -> actions.onTools(tools.holster(inserted)) }

    val latestTools = rememberUpdatedState(tools)
    val latestView = rememberUpdatedState(view)
    val latestActions = rememberUpdatedState(actions)
    val latestEnd = rememberUpdatedState(onEndEditing)
    val enabled = !reading && prefs.doublePress == DoublePressAction.TYPING
    DisposableEffect(enabled) {
        val listener: () -> Unit = {
            val now = latestTools.value
            if (now.typing) { latestEnd.value(); latestView.value?.hideKeyboard() }
            latestActions.value.onTools(now.doublePressed())
            if (!now.typing) latestView.value?.startTyping()
        }
        if (enabled) PenButtons.onDouble = listener
        onDispose { if (PenButtons.onDouble === listener) PenButtons.onDouble = null }
    }

    val step = BackLadder.next(BackState(style = style, selection = selection, tools = tools.barOpen || tools.optionsOpen))
    BackHandler(enabled = step != BackStep.LEAVE) {
        when (step) {
            BackStep.CLOSE_STYLE -> onCloseStyle()
            BackStep.DESELECT -> view?.deselect()
            BackStep.FOLD_TOOLS -> actions.onTools(tools.folded())
            else -> Unit
        }
    }
}
