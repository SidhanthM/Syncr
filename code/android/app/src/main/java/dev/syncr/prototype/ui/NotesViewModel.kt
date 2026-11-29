package dev.syncr.prototype.ui

import android.app.Application
import android.net.Uri
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import dev.syncr.prototype.link.android.LinkController
import dev.syncr.prototype.notes.writeRecovery
import kotlinx.coroutines.launch
import java.io.File

class NotesViewModel(application: Application) : AndroidViewModel(application) {
    val location = File(application.filesDir, "syncr-library").absolutePath
    private val link = LinkController.get(application)
    /** The link's own repository: it outlives this view model, so Mac changes keep syncing when the notes screen is gone. */
    val repository = link.notes
    /** Presentation only: keeps zoom through configuration changes, not across closing a note. */
    var canvasViewport: Pair<String, dev.syncr.prototype.notes.SheetMapping>? = null
    init { run { repository.loadLibrary() } }
    /** The repository stays attached to the link; only the note this screen had open is closed, as dropping the repository used to leave it. */
    override fun onCleared() { link.notesScreenGone() }
    fun run(block: suspend () -> Unit) { viewModelScope.launch { block() } }
    fun export(uri: Uri) = run {
        repository.exportRecovery { data ->
            val output = applicationResolver().openOutputStream(uri, "wt") ?: error("Destination could not be opened")
            output.use { writeRecovery(it, data) }
        }
    }
    private fun applicationResolver() = getApplication<Application>().contentResolver
}
