package dev.syncr.prototype.ui

import android.content.Context
import android.graphics.RectF
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.offset
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.paneTitle
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import dev.syncr.prototype.companion.PhoneCompanion
import dev.syncr.prototype.companion.SubscriptionClient
import dev.syncr.prototype.notes.Bounds
import dev.syncr.prototype.notes.PillSubject
import dev.syncr.prototype.notes.PillPlacement
import dev.syncr.prototype.notes.nearest
import dev.syncr.prototype.ui.theme.Radius
import dev.syncr.prototype.ui.theme.Syncr

/**
 * The pill by what was chosen: Ask (Syncr decides whether the answer is words or a drawing) and Draw. Below [box] (the
 * system's own copy menu takes the room above a selection), else above it. Screen pixels, in the canvas's own frame.
 */
@Composable
internal fun CompanionPill(box: RectF, onAsk: () -> Unit, onDraw: () -> Unit) {
    val density = LocalDensity.current
    var screen by remember { mutableStateOf(IntSize.Zero) }
    var pill by remember { mutableStateOf(IntSize.Zero) }
    Box(Modifier.fillMaxSize().onSizeChanged { screen = it }) {
        val at = with(density) {
            // The gap below clears the selection's handles.
            PillPlacement.place(Bounds(box.left, box.top, box.right, box.bottom), pill.width.toFloat(), pill.height.toFloat(),
                Bounds(0f, 0f, screen.width.toFloat(), screen.height.toFloat()), 28.dp.toPx(), 8.dp.toPx(), 8.dp.toPx(), preferBelow = true)
        }
        Row(Modifier.offset { IntOffset(at.first.toInt(), at.second.toInt()) }.onSizeChanged { pill = it }
            .background(Syncr.colors.paper, Radius.pill).semantics { paneTitle = "Ask about the passage" }) {
            PrimaryAction("Ask", onClick = onAsk)
            TextAction("Draw", onClick = onDraw)
        }
    }
}

/**
 * Handwriting with no words is marked, else answered on the page; [draw] asks for a drawing and no words. Typing ends first
 * so the field never covers the answer.
 */
internal fun ask(subject: PillSubject, vm: NotesViewModel, editor: EditorState, context: Context, draw: Boolean = false) {
    val repo = vm.repository
    val view = editor.view ?: return
    vm.run {
        if (!repo.companionEnabled()) { repo.message("Companion is off for this note."); return@run }
        if (repo.refusedWhileWriting()) return@run
        if (editor.typingText && editor.flush?.invoke() == false) return@run
        val passage = subject.passage
        val marking = subject.ink != null && passage == null
        val draft = passage?.let { runCatching { repo.textDraft(it.blockId) }.getOrNull() }
        val start = passage?.let { p -> draft?.let { nearest(it.text, p.text, p.start) } }
        val span = start?.let { PhoneCompanion.Span(it, it + passage.text.length) }
        if (passage != null && (draft?.blockId == null || span == null)) { repo.message("The passage changed. Choose it again."); return@run }
        val client = SubscriptionClient.get(context)
        val model = client.model
        val recorded = StippleDebug.answersFromRecording(context) // debug builds only
        if (model == null && (draw || marking || !recorded)) { repo.message("To ask, sign in to ChatGPT in Settings, Companion.", signIn = true); return@run }
        val title = repo.state.value.snapshot?.title.orEmpty()
        if (marking) {
            // Made ahead of the tap; taken before the pill closes, which would throw it away.
            val crop = try { subject.ink!!.await() }
            catch (e: kotlinx.coroutines.CancellationException) { throw e }
            catch (e: Exception) { repo.message(e.message ?: "Couldn't read the handwriting. Try again."); return@run }
            view.dismissChosen()
            editor.contentId = null
            if (crop == null) repo.message("There is no handwriting there to mark.")
            else markHandwriting(repo, client, crop, title, draft, span, if (draw) "" else PhoneCompanion.MARK_INSTRUCTION, model!!)
            return@run
        }
        if (draft == null || span == null) return@run
        view.dismissChosen()
        editor.contentId = null
        if (draw) sketchOnPage(repo, context, view, title, draft, span, "")
        else askOnPage(repo, context, view, title, draft, span, "")
    }
}
