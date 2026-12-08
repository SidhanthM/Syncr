package dev.syncr.prototype.notes

import android.content.Context

/** Per-note Read mode and folded threads, kept on this device, never in the note (as xnotes keeps them app-side). */
object NoteViewStore {
    private const val READING_FILE = "syncr-note-reading"
    private const val FOLDED_FILE = "syncr-note-folded"

    /** The IDs of the threads and margin cards folded on this device: the stored model has no folded state. */
    fun folded(context: Context, noteId: String): Set<String> = try {
        context.applicationContext.getSharedPreferences(FOLDED_FILE, Context.MODE_PRIVATE).getStringSet(noteId, null)?.toSet().orEmpty()
    } catch (_: Exception) { emptySet() }

    fun setFolded(context: Context, noteId: String, folded: Set<String>) {
        try {
            context.applicationContext.getSharedPreferences(FOLDED_FILE, Context.MODE_PRIVATE).edit().apply {
                if (folded.isEmpty()) remove(noteId) else putStringSet(noteId, folded)
            }.apply()
        } catch (_: Exception) { }
    }

    /** Whether the note is open in Read mode on this device: kept on the device, never in the note. */
    fun reading(context: Context, noteId: String): Boolean = try {
        context.applicationContext.getSharedPreferences(READING_FILE, Context.MODE_PRIVATE).getBoolean(noteId, false)
    } catch (_: Exception) { false }

    fun setReading(context: Context, noteId: String, reading: Boolean) {
        try {
            context.applicationContext.getSharedPreferences(READING_FILE, Context.MODE_PRIVATE).edit().apply {
                if (reading) putBoolean(noteId, true) else remove(noteId)
            }.apply()
        } catch (_: Exception) { }
    }
}
