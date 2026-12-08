package dev.syncr.prototype.ui

import androidx.compose.runtime.Composable
import dev.syncr.core.TextRole
import dev.syncr.prototype.companion.PhoneCompanion
import dev.syncr.prototype.notes.NoteCanvasView
import kotlinx.coroutines.delay

/**
 * Emulator-only (the gate of [debugHooksAllowed]): `adb shell am broadcast -a dev.syncr.prototype.DEBUG_SKETCH [--es do refused]`
 * draws a canned ink item under the open note's last paragraph, fed a few bytes at a time; `refused` feeds one the core refuses.
 */
@Composable
internal fun SketchDebugHooks(vm: NotesViewModel, canvas: NoteCanvasView?) {
    DebugReceiver("dev.syncr.prototype.DEBUG_SKETCH", key = canvas) { intent ->
        val repo = vm.repository
        val document = repo.state.value.snapshot?.textBlocks?.firstOrNull { it.role == TextRole.DOCUMENT && !it.tombstone } ?: return@DebugReceiver
        val span = PhoneCompanion.passage(document.text, document.text.length, document.text.length) ?: return@DebugReceiver
        val target = canvas?.sketchTarget(document.id, document.text.substring(span.start, span.end), span.start) ?: return@DebugReceiver
        val item = if (intent.getStringExtra("do") == "refused") REFUSED else CANNED
        vm.run {
            repo.drawSketch(target, source = { feed ->
                item.toByteArray().toList().chunked(24).forEach { feed(it.toByteArray()); delay(60) }
            }, inWords = { repo.message("Sketch refused: $it") })
        }
    }
}

private const val CANNED = """{"frame":"graph",
 "skeleton":{"shape":"tree","nodes":["f(3)","f(2)","f(1)","f(1)","f(0)"],"edges":[[0,1],[0,2],[1,3],[1,4]]},
 "steps":[{"show":["n0"],"caption":"Start at f(3)."},
          {"show":["e0","n1","e1","n2"],"caption":"It asks for f(2) and f(1)."},
          {"show":["e2","n3","e3","n4"],"caption":"f(2) asks again."}],
 "callouts":[{"kind":"brace","of":["n3","n4"],"label":"base cases","step":3}]}"""
private const val REFUSED = """{"frame":"graph","skeleton":{"shape":"chain","nodes":[],"edges":[]},"steps":[],"callouts":[]}"""
