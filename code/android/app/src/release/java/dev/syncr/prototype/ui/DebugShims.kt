package dev.syncr.prototype.ui

import android.content.Context
import androidx.compose.runtime.Composable
import dev.syncr.prototype.notes.NoteCanvasView
import dev.syncr.prototype.notes.NotesRepository
import dev.syncr.prototype.notes.TextDraft

// Release builds have no debug hooks: they live in `src/debug`. The same names here, with nothing behind them.

internal object StippleDebug {
    val freeze: Float? get() = null
    fun answersFromRecording(context: Context): Boolean = false
    suspend fun playRecording(show: (String) -> Unit): String = error("This build has no recorded answer.")
}

@Composable
internal fun AppDebugHooks(vm: NotesViewModel) = Unit

@Composable
internal fun EditorDebugHooks(repo: NotesRepository, canvas: NoteCanvasView?, noteId: String, draft: () -> TextDraft) = Unit

@Composable
internal fun SketchDebugHooks(vm: NotesViewModel, canvas: NoteCanvasView?) = Unit

internal fun softKeyboardOnly(context: Context): Boolean = false
