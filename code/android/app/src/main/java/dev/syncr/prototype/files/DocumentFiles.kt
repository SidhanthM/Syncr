package dev.syncr.prototype.files

import android.content.ClipData
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.Saver
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.core.content.FileProvider
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import dev.syncr.prototype.ui.NotesViewModel
import java.io.File
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** What the library's menus call: share a document, save a copy of it, import a file. */
class DocumentFileActions(
    val onShare: (String) -> Unit,
    val onSaveCopy: (String) -> Unit,
    val onImport: () -> Unit,
)

private const val PROBLEM_READ = "Couldn't read that file. Nothing was imported."

/**
 * The plumbing behind Share, Save a copy and Import, and the receiver of files other apps hand to Syncr. The core
 * makes every copy and reads every import; this only moves bytes between the cache folder and the system's
 * pickers and share sheet. [onOpen] shows an imported document.
 */
@Composable
fun rememberDocumentFiles(vm: NotesViewModel, onOpen: (String) -> Unit): DocumentFileActions {
    val context = LocalContext.current
    val repo = vm.repository
    val staging = remember { StagedFiles(File(context.cacheDir, "shared")) }
    val open by rememberUpdatedState(onOpen)
    // Saved: the picker can outlast this screen (a turn of the phone), and the copy waiting for it must still be found.
    var saving by rememberSaveable(stateSaver = Saver<StagedDocument?, List<String>>(
        save = { it?.let { d -> listOf(d.file.path, d.name, d.mime) } },
        restore = { StagedDocument(File(it[0]), it[1], it[2]) })) { mutableStateOf<StagedDocument?>(null) }

    fun importFrom(uri: Uri) = vm.run {
        staging.sweep(StagedFiles.KEEP_MS)
        var copy: File? = null
        // The copy's folder is made inside the try: with storage full that fails, and must be said, not crash.
        val read = try {
            val made = staging.newCopy("incoming.syncr-import").also { copy = it }
            withContext(Dispatchers.IO) {
                context.contentResolver.openInputStream(uri)?.use { input -> made.outputStream().use { input.copyTo(it) } } != null
            }
        } catch (_: Exception) { false }
        val made = copy
        val id = if (read && made != null) repo.importDocument(made.absolutePath) else { repo.showProblem(PROBLEM_READ); null }
        copy?.let(staging::discard)
        if (id != null) open(id)
    }

    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri -> if (uri != null) importFrom(uri) }
    // Octet-stream keeps the suggested name exactly as given; a made-up type can make a provider add its own extension.
    val saver = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument("application/octet-stream")) { uri ->
        val staged = saving
        saving = null
        if (uri != null || staged != null) vm.run {
            if (uri != null) {
                val file = staged?.file?.takeIf { it.exists() }
                val written = file != null && try {
                    withContext(Dispatchers.IO) {
                        context.contentResolver.openOutputStream(uri, "wt")?.use { out -> file.inputStream().use { it.copyTo(out) } } != null
                    }
                } catch (_: Exception) { false }
                if (!written) {
                    // The picker already made the file: leave no empty one that looks like a backup.
                    withContext(Dispatchers.IO) { runCatching { DocumentsContract.deleteDocument(context.contentResolver, uri) } }
                    repo.showProblem("Couldn't save the copy there. Nothing was saved.")
                }
            }
            staged?.let { staging.discard(it.file) }
        }
    }

    val incoming by IncomingFiles.uri.collectAsStateWithLifecycle()
    LaunchedEffect(incoming) {
        val uri = incoming ?: return@LaunchedEffect
        IncomingFiles.done(uri)
        importFrom(uri)
    }

    return remember(vm) {
        DocumentFileActions(
            onShare = { id -> vm.run {
                staging.sweep(StagedFiles.KEEP_MS)
                repo.stageDocument(id, staging)?.let { share(context, it) }
            } },
            onSaveCopy = { id -> vm.run {
                staging.sweep(StagedFiles.KEEP_MS)
                repo.stageDocument(id, staging)?.let { saving = it; saver.launch(it.name) }
            } },
            onImport = { picker.launch(DocumentTypes.pickerTypes) },
        )
    }
}

/** Hands [staged] to the system share sheet through the FileProvider on the cache folder. */
private fun share(context: Context, staged: StagedDocument) {
    val uri = FileProvider.getUriForFile(context, "${context.packageName}.files", staged.file)
    val send = Intent(Intent.ACTION_SEND).apply {
        type = staged.mime
        putExtra(Intent.EXTRA_STREAM, uri)
        clipData = ClipData.newRawUri(staged.name, uri)
        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
    }
    context.startActivity(Intent.createChooser(send, null).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
}
