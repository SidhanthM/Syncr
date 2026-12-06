package dev.syncr.prototype.notes

import android.content.Context

internal object NoteTitle {
    /** The title band's words: the note's own title (or its date) and the notebook and when it was edited. */
    fun display(context: Context, title: String, notebook: String?, editedMs: Long?): TitleDisplay {
        val now = System.currentTimeMillis()
        val h24 = android.text.format.DateFormat.is24HourFormat(context)
        val edited = editedMs?.let { "Edited " + dev.syncr.prototype.ui.friendlyTime(it, now, h24) }
        return TitleDisplay(dev.syncr.prototype.ui.displayTitle(title, now, h24), listOfNotNull(notebook ?: "Inbox", edited).joinToString(" · "))
    }
}
