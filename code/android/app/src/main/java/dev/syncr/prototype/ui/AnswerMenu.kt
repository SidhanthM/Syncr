package dev.syncr.prototype.ui

import android.content.Intent
import android.net.Uri
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.offset
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.IntOffset
import dev.syncr.core.NoteSnapshot
import dev.syncr.prototype.notes.heldAnswer
import kotlin.math.roundToInt

/** One hold on an answer: copy it, play its drawing again, open a page it cites. [caption] names a drawing on its own. */
@Composable
internal fun AnswerMenu(note: NoteSnapshot, id: String, at: Offset, caption: String?, replay: (String) -> Unit,
    /** For a dragged answer, which has no x. */
    remove: (() -> Unit)?, dismiss: () -> Unit) {
    val answer = heldAnswer(note, id) ?: return
    val context = LocalContext.current
    val words = answer.words.ifEmpty { caption.orEmpty() }
    Box(Modifier.offset { IntOffset(at.x.roundToInt(), at.y.roundToInt()) }) {
        SyncrMenu(true, dismiss) {
            if (words.isNotEmpty()) MenuItem("Copy", { dismiss(); copyText(context, words) })
            answer.drawing?.let { drawing -> MenuItem("Replay", { dismiss(); replay(drawing) }) }
            remove?.let { MenuItem("Remove", { dismiss(); it() }) }
            answer.sources.forEach { url ->
                MenuItem(url.substringAfter("://"), { dismiss(); runCatching { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url))) } })
            }
        }
    }
}
