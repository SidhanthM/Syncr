package dev.syncr.prototype.ui

import android.content.Context
import android.graphics.RectF
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.drawscope.scale
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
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
import dev.syncr.prototype.ui.theme.Space
import dev.syncr.prototype.ui.theme.Syncr
import dev.syncr.prototype.ui.theme.TouchTarget
import dev.syncr.prototype.ui.theme.floatingSurface
import kotlinx.coroutines.delay

internal enum class PillChoice(val word: PenWord, val spoken: String) {
    ASK(PenArtData.WORD_ASK, "Ask"), SKETCH(PenArtData.WORD_SKETCH, "Sketch"), CHALLENGE(PenArtData.WORD_CHALLENGE, "Challenge")
}

/**
 * The pill by what was chosen: Ask, Sketch and Challenge, lettered by hand; handwriting alone has no Challenge, which
 * needs typed words to hang a thread from. Below [box] (the system's own copy menu takes the room above a selection), else
 * above it. Screen pixels, in the canvas's own frame.
 */
@Composable
internal fun CompanionPill(box: RectF, words: Boolean, onChoose: (PillChoice) -> Unit) {
    val density = LocalDensity.current
    var screen by remember { mutableStateOf(IntSize.Zero) }
    var pill by remember { mutableStateOf(IntSize.Zero) }
    Box(Modifier.fillMaxSize().onSizeChanged { screen = it }) {
        val at = with(density) {
            // The gap below clears the selection's handles.
            PillPlacement.place(Bounds(box.left, box.top, box.right, box.bottom), pill.width.toFloat(), pill.height.toFloat(),
                Bounds(0f, 0f, screen.width.toFloat(), screen.height.toFloat()), 28.dp.toPx(), 8.dp.toPx(), 8.dp.toPx(), preferBelow = true)
        }
        Row(Modifier.offset { IntOffset(at.first.toInt(), at.second.toInt()) }.onSizeChanged { pill = it }.floatingSurface()
            .padding(horizontal = Space.xs).semantics { paneTitle = "Ask about the passage" }, verticalAlignment = Alignment.CenterVertically) {
            PillChoice.entries.filter { words || it != PillChoice.CHALLENGE }.forEach { choice ->
                Box(Modifier.heightIn(min = TouchTarget).clickable(role = Role.Button) { onChoose(choice) }.padding(horizontal = Space.m)
                    .semantics { contentDescription = choice.spoken }, contentAlignment = Alignment.Center) {
                    LetteredWord(choice.word)
                }
            }
        }
    }
}

/** A hand-lettered word, [height] tall. */
@Composable
private fun LetteredWord(word: PenWord, height: androidx.compose.ui.unit.Dp = 22.dp) {
    val shapes = remember(word) { PenShapes(word.art) }
    val ink = Syncr.colors.ink
    Canvas(Modifier.size(height * (word.width / PenArtData.WORD_HEIGHT), height)) {
        scale(size.height / PenArtData.WORD_HEIGHT, Offset.Zero) { for (i in shapes.outlines.indices) drawPath(shapes.of(i, 1f), ink) }
    }
}

/**
 * What the pill's [choice] does with [subject], on the phone's own ChatGPT sign-in. Handwriting is marked by Sketch, and by
 * Ask when no words were caught with it; otherwise Sketch draws under the words and Ask and Challenge stream their thread
 * onto the page. The typing session ends first, so the field never lies over what arrives.
 */
internal fun choose(choice: PillChoice, subject: PillSubject, vm: NotesViewModel, editor: EditorState, context: Context) {
    val repo = vm.repository
    val view = editor.view ?: return
    vm.run {
        if (!repo.companionEnabled()) { repo.message("Companion is off for this note."); return@run }
        if (editor.typingText && editor.flush?.invoke() == false) return@run
        val passage = subject.passage
        val marking = subject.ink != null && (choice == PillChoice.SKETCH || passage == null)
        val draft = passage?.let { runCatching { repo.textDraft(it.blockId) }.getOrNull() }
        val start = passage?.let { p -> draft?.let { nearest(it.text, p.text, p.start) } }
        val span = start?.let { PhoneCompanion.Span(it, it + passage.text.length) }
        if (passage != null && (draft?.blockId == null || span == null)) { repo.message("The passage changed. Choose it again."); return@run }
        val client = SubscriptionClient.get(context)
        val model = client.model
        val recorded = StippleDebug.answersFromRecording(context) // debug builds only
        if (model == null && (marking || choice == PillChoice.SKETCH || !recorded)) { repo.message("To ask, sign in to ChatGPT in Settings, Companion."); return@run }
        val title = repo.state.value.snapshot?.title.orEmpty()
        if (marking) {
            // Made ahead of the tap; taken before the pill closes, which would throw it away.
            val crop = try { subject.ink!!.await() }
            catch (e: kotlinx.coroutines.CancellationException) { throw e }
            catch (e: Exception) { repo.message(e.message ?: "Couldn't read the handwriting. Try again."); return@run }
            view.dismissChosen()
            editor.contentId = null
            if (crop == null) repo.message("There is no handwriting there to mark.")
            else markHandwriting(repo, client, crop, title, draft, span, if (choice == PillChoice.ASK) PhoneCompanion.MARK_INSTRUCTION else "", model!!)
            return@run
        }
        if (draft == null || span == null) return@run
        // A sketch's place is read from the page as laid out now, which may still be catching up with the last words.
        fun place() = view.sketchTarget(draft.blockId!!, draft.text.substring(span.start, span.end), span.start)
        var target = if (choice == PillChoice.SKETCH) place() else null
        var tries = 0
        while (choice == PillChoice.SKETCH && target == null && tries++ < 20) { delay(50); target = place() }
        view.dismissChosen()
        editor.contentId = null
        if (choice == PillChoice.SKETCH) {
            if (target == null) repo.message("The page is not ready for a sketch. Try again.")
            else askForSketch(repo, client, target, title, draft, span, "", model!!)
            return@run
        }
        val question = if (choice == PillChoice.CHALLENGE) PhoneCompanion.CHALLENGE_QUESTION else PhoneCompanion.DEFAULT_QUESTION
        repo.askInPlace(draft, span, question) { onText ->
            if (recorded) StippleDebug.playRecording(onText) else client.ask(model!!.id, PhoneCompanion.request(title, draft.text, span, question), onText)
        }
    }
}
