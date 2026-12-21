package dev.syncr.prototype.ui

import androidx.compose.runtime.Composable
import dev.syncr.core.TextRole
import dev.syncr.prototype.companion.PhoneCompanion
import dev.syncr.prototype.notes.NoteCanvasView
import dev.syncr.prototype.notes.SketchTarget
import dev.syncr.prototype.notes.sketchPenOverride
import kotlinx.coroutines.delay

/**
 * Emulator-only (the gate of [debugHooksAllowed]):
 * `adb shell am broadcast -a dev.syncr.prototype.DEBUG_SKETCH [--es do refused|table|sequence|axes|marks]`
 * draws a canned ink item, fed a few bytes at a time: a graph under the open note's last paragraph, or the named frame
 * there; `marks` goes on handwriting already chosen with the AI Lasso or the ring; `refused` feeds one the core refuses.
 * `--ei pens 1|2|3` sets how many pens draw this and every later sketch until the app restarts; 0 goes back to the core's.
 */
@Composable
internal fun SketchDebugHooks(vm: NotesViewModel, canvas: NoteCanvasView?) {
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
