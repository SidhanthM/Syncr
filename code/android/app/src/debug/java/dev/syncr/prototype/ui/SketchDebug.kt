package dev.syncr.prototype.ui

import androidx.compose.runtime.Composable
import dev.syncr.core.TextRole
import dev.syncr.prototype.companion.PhoneCompanion
import dev.syncr.prototype.notes.NoteCanvasView
import dev.syncr.prototype.notes.NotesRepository
import dev.syncr.prototype.notes.SketchTarget
import dev.syncr.prototype.notes.sketchPenOverride
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first

/**
 * Emulator-only (the gate of [debugHooksAllowed]):
 * `adb shell am broadcast -a dev.syncr.prototype.DEBUG_SKETCH [--es do refused|tree|thing|marks]`
 * draws a canned drawing, fed a few bytes at a time: a tree under the open note's last paragraph, or a thing (a kite)
 * there; `marks` goes on handwriting already chosen with the AI Lasso or the ring; `refused` feeds one the core refuses.
 *
 * `adb shell am broadcast -a dev.syncr.prototype.DEBUG_ANSWER [--es do words|both|itself]` puts a made-up answer under the
 * last paragraph: words, words with a kite under them, or one Syncr began by itself (a drawing alone is DEBUG_SKETCH).
 * `--ei pens 1|2|3` sets how many pens draw this and every later sketch until the app restarts; 0 goes back to the core's.
 */
@Composable
internal fun SketchDebugHooks(vm: NotesViewModel, canvas: NoteCanvasView?) {
    DebugReceiver("dev.syncr.prototype.DEBUG_ANSWER", key = canvas) { intent ->
        val repo = vm.repository
        val what = intent.getStringExtra("do") ?: "words"
        vm.run {
            val draft = repo.textDraft()
            val span = PhoneCompanion.passage(draft.text, draft.text.length, draft.text.length)
            val blockId = draft.blockId
            if (span == null || blockId == null) { repo.message("Write a paragraph to answer first."); return@run }
            val words = "A made-up answer: a kite stays up because the wind pushes on its face while the line holds it back."
            if (what == "itself") {
                repo.setCompanionMode(dev.syncr.core.CompanionMode.THINKS_WITH_YOU)
                repo.state.first { !it.unsaved && !it.busy }
                repo.saveExplanation(draft, span.start, span.end, words, agent = true, began = dev.syncr.core.Began.SUM)
                return@run
            }
            val draw: (suspend (String) -> NotesRepository.Drawing?)? = if (what != "both") null else { _ ->
                canvas?.sketchTarget(blockId, draft.text.substring(span.start, span.end), span.start)?.let { target ->
                    NotesRepository.Drawing(target, source = { feed ->
                        CannedSketch.of("thing").toByteArray().toList().chunked(24).forEach { feed(it.toByteArray()); delay(60) }
                    }, inWords = { words })
                }
            }
            val answer = if (draw == null) words else "{\"type\":\"sketch\",\"about\":\"Drawing a kite\"}\n$words"
            repo.askInPlace(draft, span, "Why does it fly?", draw = draw) { show ->
                delay(1500) // as before a model's first words
                for (end in 6..answer.length step 6) { show(answer.substring(0, end)); delay(35) }
                answer
            }
        }
    }
    DebugReceiver("dev.syncr.prototype.DEBUG_SKETCH", key = canvas) { intent ->
        val repo = vm.repository
        val name = intent.getStringExtra("do")
        if (intent.hasExtra("pens")) sketchPenOverride = intent.getIntExtra("pens", 0).takeIf { it in 1..3 }
        val item = CannedSketch.of(name)
        // Taken now: running the sketch must not depend on the pill staying open.
        val ink = if (name == "marks") canvas?.chosenInk() else null
        vm.run {
            val target = if (name == "marks") {
                val crop = ink?.await()
                canvas?.dismissChosen()
                crop?.let { SketchTarget.over(it) }
            } else {
                val document = repo.state.value.snapshot?.textBlocks?.firstOrNull { it.role == TextRole.DOCUMENT && !it.tombstone }
                val span = document?.let { PhoneCompanion.passage(it.text, it.text.length, it.text.length) }
                if (document == null || span == null) null
                else canvas?.sketchTarget(document.id, document.text.substring(span.start, span.end), span.start)
            }
            if (target == null) { repo.message("Nothing to sketch on."); return@run }
            repo.drawSketch(target, source = { feed ->
                item.toByteArray().toList().chunked(24).forEach { feed(it.toByteArray()); delay(60) }
            }, inWords = { repo.message("Sketch refused: $it") })
        }
    }
}
