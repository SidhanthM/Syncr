package dev.syncr.prototype.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyGridState
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.grid.rememberLazyGridState
import androidx.compose.foundation.clickable
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.MutableState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.syncr.core.DeletedNoteSummary
import dev.syncr.core.NoteKind
import dev.syncr.core.NoteSummary
import dev.syncr.core.NotebookSummary
import dev.syncr.prototype.notes.LibraryFilter
import dev.syncr.prototype.notes.NotesState
import dev.syncr.prototype.ui.theme.Radius
import dev.syncr.prototype.ui.theme.Space
import dev.syncr.prototype.ui.theme.Syncr

/** What the page remembers while an editor is open over it: where it was scrolled to, what was typed in the find line. */
internal class HomeState(val grid: LazyGridState, val query: MutableState<String>, val focus: FocusRequester)

@Composable
internal fun rememberHomeState(): HomeState {
    val grid = rememberLazyGridState()
    val query = rememberSaveable { mutableStateOf("") }
    val focus = remember { FocusRequester() }
    return remember(grid, query, focus) { HomeState(grid, query, focus) }
}

/** Everything the page's body asks of its screen. */
internal class HomeCallbacks(
    val onFilter: (LibraryFilter) -> Unit,
    val onNewNotebook: () -> Unit,
    val onRenameNotebook: (String) -> Unit,
    val onDeleteNotebook: (String) -> Unit,
    val onCreateNote: (title: String) -> Unit,
    val onCreateCanvas: (title: String) -> Unit,
    val onRestore: (String) -> Unit,
    val onPurge: (DeletedNoteSummary) -> Unit,
    val onFindFocus: (Boolean) -> Unit,
)

/** Minimum card width: two columns on a phone, more on wide or landscape screens (flow-v1 H.5). */
internal val CARD_MIN_WIDTH = 150.dp

/**
 * The page's body (flow-v1 H): the find line, the filter words, Continue and shelves by time, or, with something typed, the
 * flat list of what matches and the two create rows. Archived and Recently deleted are flat by date. It is one lazy grid, so a
 * library of 200 documents composes only what is on screen.
 */
@Composable
internal fun HomeContent(state: NotesState, filter: LibraryFilter, now: Long, enabled: Boolean, ready: Boolean, contentPadding: PaddingValues,
    home: HomeState, tile: TileActions, centres: TileCentres, calls: HomeCallbacks, list: Boolean = false) {
    val c = Syncr.colors
    val query by home.query
    val focusManager = LocalFocusManager.current
    val shown = remember(state.notes, filter) { state.notes.filter { filter.accepts(it.notebook, it.archived) } }
    val showNotebook = filter == LibraryFilter.All || filter == LibraryFilter.Archived
    val results = remember(state.notes, query) { HomeFind.filter(state.notes, query, { it.title }, { it.modifiedAtMs }) }
    val finding = query.isNotBlank()
    val started = ready && state.notes.isNotEmpty()
    if (started) remember { HomeEntrance.startOnce() }
    val first = androidx.compose.runtime.key(started) { tileEntrance(0) }
    val flat = filter == LibraryFilter.Archived
    val feature = if (!finding && !flat && filter != LibraryFilter.Deleted && shown.size >= 3) shown.maxByOrNull { it.modifiedAtMs } else null
    val shelves = remember(shown, feature, now) {
        Shelves.group(shown.filter { it !== feature }, { it.modifiedAtMs }, now)
    }
    val full: (androidx.compose.foundation.lazy.grid.LazyGridItemSpanScope.() -> GridItemSpan) = { GridItemSpan(maxLineSpan) }

    LazyVerticalGrid(GridCells.Adaptive(CARD_MIN_WIDTH), Modifier.fillMaxSize(), state = home.grid, contentPadding = contentPadding,
        horizontalArrangement = Arrangement.spacedBy(Space.m), verticalArrangement = Arrangement.spacedBy(Space.m)) {
        item(key = "find", span = full) {
            FindLine(query, { home.query.value = it }, onGo = {
                when (val go = HomeFind.go(results.size, query)) {
                    is HomeFind.Go.Open -> tile.onOpen(results[go.index].id, androidx.compose.ui.geometry.Offset.Zero)
                    is HomeFind.Go.CreateNote -> calls.onCreateNote(go.title)
                    HomeFind.Go.Nothing -> focusManager.clearFocus()
                }
            }, home.focus, first.progress, calls.onFindFocus)
        }
        if (!finding) item(key = "filters", span = full) {
            FilterRow(state.notebooks, filter, enabled, first.progress, calls.onFilter, calls.onNewNotebook, calls.onRenameNotebook, calls.onDeleteNotebook)
        }
        var index = 1
        when {
            !ready -> items(4, key = { "placeholder-$it" }) { PlaceholderTile() }
            finding -> {
                items(results, key = { "r-${it.id}" }, span = { GridItemSpan(maxLineSpan) }) { note ->
                    DocRow(note, state.thumbnails[note.id], showNotebook = true, now, enabled, tile, centres)
                }
                item(key = "create-note", span = full) { CreateRow("New note", query, PenArtData.NOTE, enabled) { calls.onCreateNote(HomeFind.titleOf(query)) } }
                item(key = "create-canvas", span = full) { CreateRow("New canvas", query, PenArtData.CANVAS, enabled) { calls.onCreateCanvas(HomeFind.titleOf(query)) } }
            }
            filter == LibraryFilter.Deleted -> {
                item(key = "about", span = full) {
                    Text("Deleted notes stay here for 30 days, then they're removed from this phone.", style = Syncr.type.caption, color = c.muted,
                        modifier = Modifier.padding(horizontal = Space.xs))
                }
                if (state.deleted.isEmpty()) item(key = "empty", span = full) {
                    EmptyState(SyncrIcons.Trash, "Recently deleted is empty", "Notes you delete wait here before they're gone for good.", art = EmptyArtData.search)
                }
                items(state.deleted, key = { "d-${it.id}" }, span = { GridItemSpan(maxLineSpan) }) { note ->
                    Column { DeletedRow(note, now, enabled, onRestore = { calls.onRestore(note.id) }, onPurge = { calls.onPurge(note) }); Hairline() }
                }
            }
            shown.isEmpty() -> item(key = "empty", span = full) {
                val (icon, title, hint) = emptyCopy(filter, state.notes.isEmpty())
                EmptyState(icon, title, hint, art = if (state.notes.isEmpty() && filter == LibraryFilter.All) EmptyArtData.library else EmptyArtData.notebook)
            }
            flat -> {
                if (list) items(shown.sortedByDescending { it.modifiedAtMs }, key = { it.id }, span = { GridItemSpan(maxLineSpan) }) { note ->
                    DocRow(note, state.thumbnails[note.id], showNotebook, now, enabled, tile, centres)
                } else {
                    val sorted = shown.sortedByDescending { it.modifiedAtMs }
                    val start = index
                    index += sorted.size
                    items(sorted.size, key = { sorted[it].id }) { i ->
                        DocTile(sorted[i], state.thumbnails[sorted[i].id], showNotebook, now, enabled, start + i, tile, centres)
                    }
                }
            }
            else -> {
                if (feature != null) {
                    item(key = "continue-label", span = full) { ShelfLabel("Continue", "continue", first.progress) }
                    item(key = "continue", span = full) { ContinueCard(feature, state.thumbnails[feature.id], now, enabled, tile, centres) }
                    index++
                }
                shelves.forEach { shelf ->
                    val notes = shelf.of<NoteSummary>()
                    item(key = "label-${shelf.key}", span = full) { ShelfLabel(shelf.label, shelf.key, first.progress) }
                    if (list) items(notes, key = { it.id }, span = { GridItemSpan(maxLineSpan) }) { note ->
                        DocRow(note, state.thumbnails[note.id], showNotebook, now, enabled, tile, centres)
                    } else {
                        val start = index
                        index += notes.size
                        items(notes.size, key = { notes[it].id }) { i ->
                            val note = notes[i]
                            DocTile(note, state.thumbnails[note.id], showNotebook, now, enabled, start + i, tile, centres)
                        }
                    }
                }
            }
        }
    }
}

/** The last two rows of a search: make a note or a canvas with what was typed as its title. */
@Composable
private fun CreateRow(what: String, typed: String, art: PenArt, enabled: Boolean, onClick: () -> Unit) {
    val c = Syncr.colors
    val title = HomeFind.titleOf(typed)
    Row(Modifier.fillMaxWidth().heightIn(min = 56.dp).clip(Radius.s).pressGrain(Radius.s, enabled = enabled)
        .clickable(enabled = enabled && title.isNotEmpty(), role = Role.Button, onClick = onClick)
        .semantics(mergeDescendants = true) { contentDescription = "$what called $title" }
        .padding(horizontal = Space.xs), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Space.m)) {
        PenAction(art, c.ink, size = 26.dp)
        Text("$what “$title”", style = Syncr.type.body, color = c.ink, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}

/** Icon, line and hint for an empty place. */
internal fun emptyCopy(filter: LibraryFilter, libraryEmpty: Boolean): Triple<ImageVector, String, String?> = when {
    filter == LibraryFilter.Archived -> Triple(SyncrIcons.Archive, "Nothing archived",
        "Long-press a note and choose Archive to keep it out of the way without deleting it.")
    libraryEmpty && filter == LibraryFilter.All -> Triple(SyncrIcons.Pen, "No notes yet",
        "Start with the nib below. Notes stay on this phone.")
    filter == LibraryFilter.Inbox -> Triple(SyncrIcons.Folder, "Inbox is empty", "Notes without a notebook land here.")
    filter is LibraryFilter.Notebook -> Triple(SyncrIcons.Folder, "Nothing in ${quoted(filter.name)} yet",
        "New notes made here go into this notebook.")
    else -> Triple(SyncrIcons.Pen, "No notes here", "Archived notes are under Archived.")
}

/** Card thumbnails are 4:5, like the design's tall cards showing the top of the page. */
internal const val CARD_ASPECT = 0.8f
