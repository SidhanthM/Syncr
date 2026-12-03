package dev.syncr.prototype.ui

import android.content.Context
import android.os.SystemClock
import android.util.Log
import androidx.compose.runtime.Composable
import androidx.compose.runtime.rememberCoroutineScope
import dev.syncr.prototype.editor.TextSel
import dev.syncr.prototype.link.TextTrace
import dev.syncr.prototype.notes.NoteCanvasView
import dev.syncr.prototype.notes.NotesRepository
import dev.syncr.prototype.notes.TextDraft
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/**
 * Emulator-only (the gate of [debugHooksAllowed]): `DEBUG_TEXT_TRACE --es do on|off|reset|report` turns the typed-text trace
 * ([TextTrace], remaining-v1 L.2) on and off and logs its line under `SyncrText`. The typing driver itself lives in the
 * editor ([TEXT_TYPE_BURST]), which must be open.
 */
@Composable
internal fun TextDebugHooks() {
    DebugReceiver(TEXT_TRACE) { intent ->
        when (intent.getStringExtra("do")) {
            "on" -> TextTrace.enabled = true
            "off" -> TextTrace.enabled = false
            "reset" -> TextTrace.reset()
            "report" -> Log.i(TEXT_TAG, TextTrace.report())
        }
        Log.i(TEXT_TAG, "trace ${intent.getStringExtra("do")} enabled=${TextTrace.enabled}")
    }
}

internal const val TEXT_TAG = "SyncrText"
private const val TEXT_TRACE = "dev.syncr.prototype.DEBUG_TEXT_TRACE"

/** `DEBUG_TYPE_BURST --ei count 15 --ei interval 100 --ei bursts 8 --ei gap 1500`: keys typed at the caret of the open editor. */
internal const val TEXT_TYPE_BURST = "dev.syncr.prototype.DEBUG_TYPE_BURST"
private const val FOREIGN_EDIT = "dev.syncr.prototype.DEBUG_FOREIGN_EDIT"

/** The hooks of the open text editor: a broadcast stores another "device's" edit under the field, or types bursts of keys into it. */
@Composable
internal fun EditorDebugHooks(repo: NotesRepository, canvas: NoteCanvasView?, noteId: String, draft: () -> TextDraft) {
    val scope = rememberCoroutineScope()
    // Stores another "device's" edit under the open field, to show the conflict line.
    DebugReceiver(FOREIGN_EDIT, key = noteId) {
        scope.launch {
            val stored = repo.textDraft(draft().blockId, draft().place)
            runCatching { repo.saveText(stored, stored.text + "\nedited elsewhere") }
        }
    }
    // The latency driver (remaining-v1 L.2): bursts of keys typed into this editor at the caret, as a person would.
    DebugReceiver(TEXT_TYPE_BURST, key = noteId) { i ->
        val count = i.getIntExtra("count", 15); val interval = i.getIntExtra("interval", 100).toLong()
        val bursts = i.getIntExtra("bursts", 1); val gap = i.getIntExtra("gap", 1500).toLong()
        scope.launch {
            repeat(bursts) {
                val start = SystemClock.uptimeMillis()
                for (k in 0 until count) {
                    delay(maxOf(0L, start + k * interval - SystemClock.uptimeMillis()))
                    val live = canvas?.currentText() ?: return@launch
                    canvas.applyText(TextSel(live.text.substring(0, live.lo) + "p" + live.text.substring(live.hi), live.lo + 1))
                }
                delay(gap)
            }
            Log.i(TEXT_TAG, "typed bursts=$bursts count=$count interval=$interval")
        }
    }
}

/** On an emulator, `settings put global syncr_soft_keyboard_only 1` pretends there is no hardware keyboard. */
internal fun softKeyboardOnly(context: Context): Boolean = debugHooksAllowed(context) && runCatching {
    android.provider.Settings.Global.getInt(context.contentResolver, "syncr_soft_keyboard_only", 0) == 1 }.getOrDefault(false)
