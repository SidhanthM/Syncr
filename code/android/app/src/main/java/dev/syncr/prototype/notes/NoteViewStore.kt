package dev.syncr.prototype.notes

import android.content.Context

/** Per-note Read mode kept on this device, never in the note (as xnotes keeps them app-side). */
object NoteViewStore {
    private const val READING_FILE = "syncr-note-reading"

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
