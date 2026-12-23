package dev.syncr.prototype.ui

import android.app.Application
import android.net.Uri
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import dev.syncr.prototype.notes.NotesRepository
import dev.syncr.prototype.notes.writeRecovery
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import java.io.File

class NotesViewModel(application: Application) : AndroidViewModel(application) {
    val location = File(application.filesDir, "syncr-library").absolutePath
    /** The app's repository: it outlives this view model, so Mac changes keep syncing when the notes screen is gone. */
    val repository = NotesRepository.get(application)
    /** Presentation only: keeps zoom through configuration changes, not across closing a note. */
    var canvasViewport: Pair<String, dev.syncr.prototype.notes.SheetMapping>? = null
    init { run { repository.loadLibrary() } }
    /** The repository stays; only the note this screen had open is closed. */
    override fun onCleared() { repository.screenGone() }
    fun run(block: suspend () -> Unit) { viewModelScope.launch { block() } }
    /** Like [run], for work that may be stopped. */
    fun launch(block: suspend () -> Unit): Job = viewModelScope.launch { block() }
    /** The ask a sheet is showing; it lives here so a turn of the phone does not end it. */
    internal val askRun = AskRun()
    fun export(uri: Uri) = run {
        repository.exportRecovery { data ->
            val output = applicationResolver().openOutputStream(uri, "wt") ?: error("Destination could not be opened")
            output.use { writeRecovery(it, data) }
        }
    }
    private fun applicationResolver() = getApplication<Application>().contentResolver
}
