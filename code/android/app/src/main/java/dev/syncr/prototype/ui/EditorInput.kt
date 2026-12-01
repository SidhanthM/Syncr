package dev.syncr.prototype.ui

import androidx.activity.compose.BackHandler
import androidx.compose.runtime.Composable
import dev.syncr.prototype.notes.BackLadder
import dev.syncr.prototype.notes.BackState
import dev.syncr.prototype.notes.BackStep
import dev.syncr.prototype.notes.NoteCanvasView

/**
 * The editor's pen and Back rules, composed for the whole editor whether a text field is open or not (flow-v1 I.1, I.3, I.4): the
 * holster listener and the Back ladder's rungs above the keyboard. The pen's button opens the tool wheel (in the canvas view).
 */
@Composable
internal fun EditorInput(tools: ToolState, actions: NoteActions, view: NoteCanvasView?, reading: Boolean, selection: Boolean,
    style: Boolean = false, onCloseStyle: () -> Unit = {}, onEndEditing: () -> Unit) {
    PenHolsterEffect { inserted -> actions.onTools(tools.holster(inserted)) }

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
