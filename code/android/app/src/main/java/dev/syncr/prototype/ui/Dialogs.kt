package dev.syncr.prototype.ui

import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.size
import androidx.compose.ui.draw.clip
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import dev.syncr.prototype.ui.theme.Radius
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.syncr.prototype.notes.notebookNameProblem
import dev.syncr.prototype.ui.theme.Space
import dev.syncr.prototype.ui.theme.Syncr
import dev.syncr.prototype.ui.theme.TouchTarget

/* Note and notebook dialogs. Their decisions (what is allowed) live in the repository and the caller. */

/** Quotes a user-supplied name for a dialog title. */
internal fun quoted(name: String) = "“$name”"

@Composable
fun RenameDialog(initial: String, onDismiss: () -> Unit, onSave: (String) -> Unit) {
    NameDialog("Rename note", "Title", initial, problem = { if (it.isBlank()) "" else null }, onDismiss, onSave)
}

/** Name entry for a renamed notebook. Trims, and blocks reserved names and case-insensitive duplicates. */
@Composable
fun NotebookNameDialog(heading: String, initial: String, existing: List<String>, renaming: String?, onDismiss: () -> Unit,
    onSave: (String) -> Unit) {
    NameDialog(heading, "Name", initial, problem = { notebookNameProblem(it, existing, renaming) }, onDismiss, onSave)
}

/** A new notebook: its name, and the glyph it wears, the folder to start (the choice is kept on this device only). */
@Composable
fun NewNotebookDialog(existing: List<String>, onDismiss: () -> Unit, onSave: (name: String, glyph: String) -> Unit) {
    var glyph by remember { mutableStateOf(NotebookGlyphs.all.first().first) }
    NameDialog("New notebook", "Name", "", problem = { notebookNameProblem(it, existing, null) }, onDismiss, onSave = { onSave(it, glyph) },
        below = { NotebookGlyphGrid(glyph, { glyph = it }, Modifier.padding(top = Space.m)) })
}

/** "Change glyph…" from a notebook's long-press menu: the twelve, the current one marked; a tap chooses it. */
@Composable
fun NotebookGlyphDialog(name: String, current: String?, onDismiss: () -> Unit, onPick: (String) -> Unit) {
    SyncrDialog(onDismiss, title = "Glyph for ${quoted(name)}", confirm = { TextAction("Cancel", onDismiss) }) {
        val exit = LocalDialogExit.current
        NotebookGlyphGrid(current, { glyph -> exit?.leave { onPick(glyph) } ?: onPick(glyph) })
    }
}

/** The twelve notebook glyphs as a grid of radio buttons, four to a row; each is spoken by its name. */
@Composable
private fun NotebookGlyphGrid(selected: String?, onPick: (String) -> Unit, modifier: Modifier = Modifier) {
    val c = Syncr.colors
    Column(modifier.fillMaxWidth().selectableGroup(), verticalArrangement = Arrangement.spacedBy(Space.xs)) {
        NotebookGlyphs.all.chunked(4).forEach { row ->
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                row.forEach { (name, art) ->
                    val on = name == selected
                    Box(Modifier.size(TouchTarget).clip(Radius.s).border(if (on) 1.5.dp else 1.dp, if (on) c.accent else c.lineStrong, Radius.s)
                        .selectable(on, role = Role.RadioButton) { onPick(name) }
                        .semantics { contentDescription = name }, contentAlignment = Alignment.Center) {
                        PenAction(art, c.ink, size = 28.dp)
                    }
                }
            }
        }
    }
}

/**
 * One text field, focused with its text selected, and anything [below] it. [problem] returns why the name can't be saved (an
 * empty string blocks saving without showing a message), shown only once the user has typed.
 */
@Composable
private fun NameDialog(heading: String, fieldLabel: String, initial: String, problem: (String) -> String?,
    onDismiss: () -> Unit, onSave: (String) -> Unit, below: @Composable () -> Unit = {}) {
    var value by remember { mutableStateOf(TextFieldValue(initial, TextRange(0, initial.length))) }
    var touched by remember { mutableStateOf(false) }
    val focus = remember { FocusRequester() }
    val issue = problem(value.text)
    val save = { if (issue == null) onSave(value.text.trim()) }
    LaunchedEffect(Unit) { focus.requestFocus() }
    SyncrDialog(onDismiss, title = heading,
        confirm = { PrimaryAction("Save", enabled = issue == null, onClick = save) },
        dismiss = { TextAction("Cancel", onDismiss) }) {
        val exit = LocalDialogExit.current
        Column {
            SyncrTextField(value, { value = it; touched = true }, Modifier.fillMaxWidth().focusRequester(focus),
                label = fieldLabel, singleLine = true, error = if (touched && !issue.isNullOrEmpty()) issue else null,
                keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.Sentences, imeAction = ImeAction.Done),
                keyboardActions = KeyboardActions(onDone = { if (issue == null) exit?.leave { save() } ?: save() }))
            below()
        }
    }
}

/** One question: the notebook's notes are kept, in the Inbox. */
@Composable
fun DeleteNotebookDialog(name: String, noteCount: Long, onDismiss: () -> Unit, onDelete: () -> Unit) {
    SyncrDialog(onDismiss, title = "Delete ${quoted(name)}?",
        confirm = { PrimaryAction("Delete", tone = ActionTone.DESTRUCTIVE, onClick = onDelete) },
        dismiss = { TextAction("Cancel", onDismiss) }) {
        DialogText(if (noteCount > 0) "Its notes move to the Inbox." else "It's empty, so no notes are affected.")
    }
}

/** Inbox or any notebook, as a radio list; the current one is checked. */
@Composable
fun MoveNoteDialog(title: String, current: String?, notebooks: List<String>, onDismiss: () -> Unit, onPick: (String?) -> Unit) {
    val c = Syncr.colors
    SyncrDialog(onDismiss, title = "Move ${quoted(title)}", confirm = { TextAction("Cancel", onDismiss) }) {
        Column(Modifier.selectableGroup().verticalScroll(rememberScrollState())) {
            (listOf<String?>(null) + notebooks).forEach { target ->
                val selected = target == current
                Row(Modifier.fillMaxWidth().heightIn(min = TouchTarget)
                    .selectable(selected, role = Role.RadioButton) { onPick(target) }
                    .padding(vertical = Space.s), verticalAlignment = Alignment.CenterVertically) {
                    SyncrIcon(PenArtData.FOLDER, c.muted, size = 20.dp)
                    Text(target ?: "Inbox", style = Syncr.type.body, color = c.ink, maxLines = 1, overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f).padding(horizontal = Space.m))
                    if (selected) SyncrIcon(PenArtData.CHECK, c.ink, size = 20.dp)
                }
            }
            if (notebooks.isEmpty()) DialogDetail("Make one with New notebook in the folders list.", Modifier.padding(top = Space.s))
        }
    }
}

/**
 * The one question before a note is deleted for good. Keeping it is the safe answer: it has the pen's line and the focus, so
 * Return presses it, and Back or Esc leave the note too.
 */
@Composable
fun DeleteNoteDialog(title: String, onKeep: () -> Unit, onDelete: () -> Unit) {
    val context = androidx.compose.ui.platform.LocalContext.current
    val mac = remember(context) { dev.syncr.prototype.link.android.LinkController.get(context) }.state.collectAsState().value.pairedMac
    val focus = remember { FocusRequester() }
    LaunchedEffect(Unit) { focus.requestFocus() }
    SyncrDialog(onKeep, title = "Delete ${quoted(title)} for good?",
        confirm = { TextAction("Delete for good", onDelete, tone = ActionTone.DESTRUCTIVE) },
        dismiss = { PrimaryAction("Keep it", modifier = Modifier.focusRequester(focus), onClick = onKeep) }) {
        DialogText((if (mac == null) "" else "It goes from this phone and from $mac. ") + "Nothing can bring it back.")
    }
}

/** Shown when a note with fixed pages is refused on open: Syncr no longer has fixed pages (decision 57). */
@Composable
fun FixedPagesDialog(title: String, onClose: () -> Unit) {
    SyncrDialog(onClose, title = quoted(title), confirm = { TextAction("Close", onClose) }) {
        DialogText("This note has fixed pages, which Syncr no longer has.")
        DialogDetail("It stays in your library; delete it from there if you don't need it.")
    }
}
